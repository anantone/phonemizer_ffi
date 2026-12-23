#!/usr/bin/env ruby
# frozen_string_literal: true

require 'ffi'
require_relative 'phonemizer_ffi/version'

# Drop-in replacement for the espeak-ng CLI wrapper (the `phonemizer` gem),
# calling the espeak-ng C library directly via FFI — no process spawned per
# word.
#
#   apt install libespeak-ng-dev       # Debian/Ubuntu
#   brew install espeak-ng             # macOS (the lib is keg-only, see below)
#
# If the library lives outside the default search path (e.g. a keg-only
# Homebrew install), set PHONEMIZER_ESPEAK_LIB in the environment before
# loading this file:
#
#   ENV["PHONEMIZER_ESPEAK_LIB"] =
#     %x(brew --prefix espeak-ng).strip + "/lib/libespeak-ng.dylib"
#
# Requires Ruby >= 3.3.
#
# Text is UTF-8: input strings are read as UTF-8 whatever the locale (see
# #utf8) and the library's output is read as UTF-8 too.
#
# Thread safety: libespeak-ng keeps global state (selected voice), so all
# calls into it, and every access to the transcription cache, are
# serialized through a process-wide mutex. It is safe to call Phonemizer
# from multiple threads, but transcriptions will be serialized.
#
# Backend contract (verified against libespeak-ng 1.1.51):
#   espeak_TextToPhonemes translates one *clause* per call — the text up to
#   a comma, semicolon, colon, period or similar terminator — while advancing
#   its text pointer, and returns NULL at end of input. Words within the same
#   clause influence each other (liaisons, pronounced final consonants).
#
#   IMPORTANT difference from the CLI binary: the function offers NO isolation
#   between concatenated chunks — newlines are just spaces and adjacent chunks
#   merge. Grouping several words into one buffer would therefore silently
#   corrupt the results; each piece gets its own call. It is still an
#   in-process function call, far cheaper than the CLI's fork+exec per word.
#
#   --ipa corresponds to bit 1 of phonememode (0x02); --sep to bits 8-23. The
#   phonemize pipeline asks espeak for the \x01 sentinel byte as inter-phone
#   separator whenever a phone_sep is requested, so any user phone_sep
#   (multi-character, spaces, "-") can be substituted on the output in a
#   single pass without collision risk; espeak_raw, on the other hand,
#   passes single-byte separators through as-is, like --sep.
#
#   Parity with the phonemizer gem (espeak-ng 1.52): the output is the same,
#   punctuation and the spaces next to it included, with or without
#   phone_sep, as long as strip_stress is on (the default). With
#   strip_stress: false, espeak-ng's CLI stresses a lone monosyllable
#   ("dˈə-") where its library does not ("də-").
module Phonemizer
  module_function

  class Error < StandardError; end

  DEFAULT_LANGUAGE = 'en-us'

  # Kept for API compatibility with the CLI wrapper. In-process calls are
  # cheap and libespeak-ng is not thread-safe: there is nothing to pool.
  # All espeak calls are serialized through ESPEAK_LOCK instead.
  DEFAULT_WORKERS = 1

  # espeak emits parenthesized language tags on language switches, e.g.
  # (en) / (fr) / (pt-br); the pattern covers any tag espeak may emit.
  LANG_SWITCH = /\((?:[a-z]{2,3}(?:-[a-z0-9]+)*)\)/

  # Marks of a number, which espeak-ng reads with it: a decimal point or
  # comma (3,14), % and $ after a number, spaced or not (12 %), $ before one
  # ($5). Elsewhere they are punctuation. The other symbols (=, <, #…) always
  # are: espeak-ng skips some of them without a word.
  NUMBER_MARK = /(?<=\d)[.,](?=\d)|(?<=\d|\d[ \u00A0\u202F])[%$]|\$(?=\d)/

  # Hyphens that stay in the word with hyphens: :join, those between two
  # letters (peut-être -> pøtɛtʁ). Except after s, x or z before a vowel or an
  # h: espeak-ng would make a liaison there, wrong after a noun (arcs-en-ciel
  # -> aʁkzɑ̃sjɛl). The scansion gem relies on it: it leaves a hyphen there to
  # mean "no liaison", and writes a space where there is one (États Unis).
  # (Capitals listed: up to Ruby 3.4, (?i:) misses the accented ones here.)
  VOWEL_OR_H = 'aeiouyhàâäéèêëîïôöùûüœæAEIOUYHÀÂÄÉÈÊËÎÏÔÖÙÛÜŒÆ'
  WORD_HYPHEN = /(?<=[\p{L}\p{M}])-(?=\p{L})(?!(?<=[sxzSXZ]-)[#{VOWEL_OR_H}])/

  # Characters espeak would try to pronounce; we split them out instead.
  # Apostrophes are EXCLUDED on purpose: they must stay inside the word they
  # elide (aujourd'hui, l'instar). Cutting them would transcribe the two
  # halves separately and lose the liaison consonants (oʒuʁdɥi -> oʒuʁ + yi).
  # Marks of a number (NUMBER_MARK) stay with it too.
  MARK = /[[:punct:]&&[^'’‘]]/
  PUNCT = /((?:(?!#{NUMBER_MARK})#{MARK})+)/
  PUNCT_JOIN = /((?:(?!#{NUMBER_MARK}|#{WORD_HYPHEN})#{MARK})+)/

  # A part cut out by PUNCT, as opposed to a piece that keeps a mark (3,14).
  ONLY_PUNCT = /\A#{MARK}+\z/

  HYPHEN_MODES = %i[split join].freeze

  # Transcription cache keyed on [piece, language, phonememode] -> raw IPA.
  # This is the expensive part (the FFI call). Post-processing (stress
  # stripping, separator substitution, language-switch removal) is cheap
  # string work and is NOT cached — so the hit rate is maximized across
  # calls that differ only in formatting options (any non-empty phone_sep
  # shares the same raw entries, since espeak always gets the sentinel).
  #
  # Bounded: it never holds more than MAX_CACHE_SIZE entries. When a batch
  # would overflow it, it is wiped wholesale first. Results are always
  # returned from a batch-local map, never re-read from the cache, so an
  # eviction can never blank out a batch's output.
  #
  # Only ever accessed with ESPEAK_LOCK held.
  IPA_CACHE = {} # rubocop:disable Style/MutableConstant
  MAX_CACHE_SIZE = 50_000

  # Safety cap for the clause-draining loop. A healthy call returns 1-2
  # clauses; anything above this indicates a bug in the C library or input.
  MAX_CLAUSES = 1000

  # Serializes every call into libespeak-ng (global voice state, init) and
  # every read or write of IPA_CACHE.
  ESPEAK_LOCK = Mutex.new

  LANGUAGE_SWITCH_MODES = %i[remove keep].freeze

  # ---------------------------------------------------------------- FFI

  # Bindings for libespeak-ng (espeak_Initialize, espeak_TextToPhonemes, …).
  module LibEspeak
    extend FFI::Library

    LIBRARY_CANDIDATES = [
      ENV.fetch('PHONEMIZER_ESPEAK_LIB', nil),
      'libespeak-ng.so.1', 'libespeak-ng.so',
      'libespeak-ng.1.dylib', 'libespeak-ng.dylib',
      # Homebrew (keg-only or linked), Apple Silicon then Intel prefixes
      '/opt/homebrew/opt/espeak-ng/lib/libespeak-ng.dylib',
      '/opt/homebrew/lib/libespeak-ng.dylib',
      '/usr/local/opt/espeak-ng/lib/libespeak-ng.dylib',
      '/usr/local/lib/libespeak-ng.dylib'
    ].compact.freeze

    begin
      ffi_lib LIBRARY_CANDIDATES
    rescue LoadError => e
      raise LoadError,
            "phonemizer_ffi: could not load libespeak-ng (#{e.message}). " \
            'Install it (apt install libespeak-ng-dev / brew install espeak-ng) ' \
            'or set PHONEMIZER_ESPEAK_LIB to the full path of the shared library.'
    end

    AUDIO_OUTPUT_SYNCHRONOUS = 2       # no audio output, no async queue
    CHARS_UTF8               = 1       # espeakCHARS_UTF8
    INITIALIZE_DONT_EXIT     = 0x8000  # return an error value instead of exit()
    PHONEME_IPA              = 0x02    # bit 1 of phonememode: IPA output

    EE_OK             = 0
    EE_INTERNAL_ERROR = -1

    # Sentinel inter-phone separator requested from espeak (encoded in bits
    # 8-23 of phonememode). \x01 never appears in IPA output, so substituting
    # it afterwards with the user's phone_sep cannot collide.
    SEP_CHAR = "\x01"

    attach_function :espeak_Initialize, %i[int int pointer int], :int
    attach_function :espeak_SetVoiceByName, [:string], :int
    attach_function :espeak_SetVoiceByProperties, [:pointer], :int
    # C signature (speak_lib.h, espeak-ng 1.51+):
    #   const char *espeak_TextToPhonemes(const void **textptr, int textmode, int phonememode);
    attach_function :espeak_TextToPhonemes, %i[pointer int int], :string

    # espeak_VOICE — only the fields we fill in; the rest stay zero.
    # NOTE: FFI forbids assigning :string struct fields inline (read-only
    # shortcuts for char*). char* members are declared :pointer and fed a
    # NUL-terminated string held in a MemoryPointer.
    class Voice < FFI::Struct
      layout :name, :pointer, :languages, :pointer, :identifier, :pointer,
             :gender, :uint8, :age, :uint8, :variant, :uint8, :xx1, :uint8,
             :score, :int, :spare, :pointer
    end

    module_function

    # espeak-ng phonememode flags: always IPA; in separator mode the
    # sentinel character is OR-ed into bits 8+.
    def phonememode(phone_sep)
      mode = PHONEME_IPA
      mode |= (SEP_CHAR.ord << 8) unless phone_sep.empty?
      mode
    end

    # espeak_Initialize must run once before anything else. Idempotent.
    # Called with ESPEAK_LOCK held.
    def init!
      return true if @initialized

      rate = espeak_Initialize(AUDIO_OUTPUT_SYNCHRONOUS, 0, nil,
                               INITIALIZE_DONT_EXIT)
      raise Error, 'espeak_Initialize failed: is espeak-ng-data installed?' if rate == EE_INTERNAL_ERROR

      @initialized = true
    end
  end

  # ---------------------------------------------------------------- public API

  # Input: a String (one utterance) or an Array of words; nil and other
  # objects are read through to_s.
  # Returns a String (or an Array of Strings, matching the input shape).
  #
  # Options:
  #   language:        espeak voice, default "en-us"
  #   phone_sep:       inserted between phones, default "" (mɑ̃ʒe)
  #   word_sep:        joins multi-word utterances,  default " "
  #   strip_stress:    remove ˈ ˌ from the output,   default true
  #   language_switch: :remove (default) or :keep
  #   hyphens:         :split (default) transcribes the parts of a compound
  #                    apart, :join as one word (see WORD_HYPHEN)
  #   workers:         accepted, ignored (API compatibility)
  #
  # Raises ArgumentError for an empty language, an unknown language_switch
  # or hyphens, text that is not UTF-8 or holds a NUL byte; Phonemizer::Error when
  # espeak-ng fails (e.g. unknown voice).
  def phonemize(words, language: DEFAULT_LANGUAGE, phone_sep: '',
                word_sep: ' ', strip_stress: true, language_switch: :remove,
                hyphens: :split, workers: nil) # rubocop:disable Lint/UnusedMethodArgument
    validate_language_switch!(language_switch)
    validate_hyphens!(hyphens)
    language = voice(language)
    phone_sep = phone_sep.to_s
    word_sep = word_sep.to_s

    if words.is_a?(Array)
      phonemize_batch(words, language:, phone_sep:, word_sep:,
                             strip_stress:, language_switch:, hyphens:)
    else
      phonemize_batch([words], language:, phone_sep:, word_sep:,
                               strip_stress:, language_switch:, hyphens:).first
    end
  end

  # Clears the process-wide transcription cache. Returns nil.
  def clear_cache
    ESPEAK_LOCK.synchronize { IPA_CACHE.clear }
    nil
  end

  # CLI-wrapper compatibility: raw transcription of one utterance. Returns
  # the raw IPA (stress marks, liaison hyphens and language tags intact).
  # Deliberately bypasses IPA_CACHE: raw output is for diagnostics, and
  # caching it would double the memory footprint for rarely-repeated calls.
  def espeak_raw(text, language, phone_sep: nil)
    sep = phone_sep.to_s
    text = utf8(text)

    with_voice(voice(language)) do
      if sep.empty?
        transcribe_piece(text, LibEspeak::PHONEME_IPA)
      elsif sep.bytesize == 1
        mode = LibEspeak::PHONEME_IPA | (sep.getbyte(0) << 8)
        transcribe_piece(text, mode)
      else
        out = transcribe_piece(text, LibEspeak.phonememode(sep))
        out.gsub(LibEspeak::SEP_CHAR, sep)
      end
    end
  end

  # ---------------------------------------------------------------- pipeline

  # Phonemizes a whole batch: split punctuation out of every unique word,
  # transcribe every unique clean piece once (cache-backed), then stitch
  # each word back together from a batch-local piece -> IPA map.
  def phonemize_batch(words, language:, phone_sep:, word_sep:,
                      strip_stress:, language_switch:, hyphens:)
    words = words.map { |w| utf8(w) }
    chunks_by_word = words.uniq.to_h { |w| [w, split_punctuation(w, hyphens)] }
    # Pieces are transcribed stripped: the whitespace around a piece (the
    # space in "hello, world") comes back as word_sep in #stitch.
    pieces = chunks_by_word.values.flatten.grep_v(ONLY_PUNCT).map(&:strip).reject(&:empty?).uniq
    ipa_map = transcribe_pieces(pieces, language, LibEspeak.phonememode(phone_sep))

    words.map do |w|
      stitch(chunks_by_word[w], ipa_map, phone_sep:, word_sep:,
                                         strip_stress:, language_switch:)
    end
  end

  # ---------------------------------------------------------------- internals

  # pieces -> { piece => raw IPA }. Cache hits are served from IPA_CACHE,
  # misses go through a single voice selection and one FFI call each. The
  # returned map is batch-local, so evicting the shared cache cannot lose
  # anything this batch needs.
  def transcribe_pieces(pieces, language, mode)
    ESPEAK_LOCK.synchronize do
      ipa_map = {}
      pending = []
      pieces.each do |piece|
        key = [piece, language, mode]
        IPA_CACHE.key?(key) ? ipa_map[piece] = IPA_CACHE[key] : pending << piece
      end

      unless pending.empty?
        select_voice(language)
        IPA_CACHE.clear if IPA_CACHE.size + pending.size > MAX_CACHE_SIZE
        pending.each do |piece|
          ipa = transcribe_piece(piece, mode)
          ipa_map[piece] = ipa
          IPA_CACHE[[piece, language, mode]] = ipa if IPA_CACHE.size < MAX_CACHE_SIZE
        end
      end

      ipa_map
    end
  end

  # utterance -> [piece, punct, piece, punct, ...]. The whitespace around
  # the whole utterance is dropped; the whitespace next to punctuation stays
  # in the pieces, for #stitch.
  # hyphens: :join keeps those of WORD_HYPHEN in the pieces.
  def split_punctuation(word, hyphens = :split)
    word.strip.split(hyphens == :join ? PUNCT_JOIN : PUNCT).reject(&:empty?)
  end

  # Reassemble one utterance from its pre-split chunks, using ipa_map
  # (stripped piece -> raw IPA) for the non-punctuation chunks. Whitespace
  # around a piece, a word boundary next to punctuation, becomes word_sep.
  def stitch(parts, ipa_map, phone_sep:, word_sep:, strip_stress:,
             language_switch:)
    parts.map do |part|
      next part if ONLY_PUNCT.match?(part) # punctuation: verbatim

      core = part.strip
      next word_sep if core.empty? # whitespace between two punctuation runs

      raw = ipa_map.fetch(core) { raise Error, "internal: no transcription for #{core.inspect}" }
      lead = part.match?(/\A\s/) ? word_sep : ''
      trail = part.match?(/\s\z/) ? word_sep : ''
      lead + post_process(raw, phone_sep:, word_sep:, strip_stress:, language_switch:) + trail
    end.join
  end

  # Applies all formatting transformations to a raw IPA string. With
  # strip_stress, the "-" espeak-ng emits as a liaison marker (e.g.
  # "les amis" -> "le-z ami") is dropped with the stress marks, in both
  # modes: a user-chosen "-" phone separator is only inserted afterwards.
  def post_process(ipa, phone_sep:, word_sep:, strip_stress:, language_switch:)
    ipa = ipa.gsub(LANG_SWITCH, '') if language_switch == :remove

    if phone_sep.empty?
      # Contiguous mode: whitespace separates words. Working on tokens keeps
      # a removed language tag from leaving a doubled separator.
      words = ipa.split
      words = words.map { |word| word.delete('ˈˌ-') } if strip_stress
      words.reject(&:empty?).join(word_sep)
    else
      join_phones(ipa, phone_sep:, word_sep:, strip_stress:)
    end
  end

  # Sep mode: the \x01 sentinel separates phones and a space separates
  # words. Works on tokens, so phone_sep and word_sep can contain any
  # characters without collision, and a phone or word left empty (a removed
  # mark or tag, a sentinel at a word's edge) leaves no separator behind.
  def join_phones(ipa, phone_sep:, word_sep:, strip_stress:)
    ipa.split.filter_map do |word|
      phones = word.split(LibEspeak::SEP_CHAR)
      phones = phones.map { |phone| phone.delete('ˈˌ-') } if strip_stress
      phones = phones.reject(&:empty?)
      phones.join(phone_sep) unless phones.empty?
    end.join(word_sep)
  end

  # Voice selection: mirrors the espeak-ng CLI. SetVoiceByName first,
  # fallback to SetVoiceByProperties for pure language codes.
  #
  # The languages field must be a NUL-terminated char*: Ruby's :string
  # coercion only applies to function arguments, not struct fields.
  #
  # Must be called with ESPEAK_LOCK held: espeak keeps the selected voice in
  # global state, so two threads picking different voices would corrupt
  # each other's output.
  def select_voice(language)
    language = language.to_s
    LibEspeak.init!
    rc = LibEspeak.espeak_SetVoiceByName(language)
    if rc != LibEspeak::EE_OK
      lang = FFI::MemoryPointer.from_string(language)
      spec = LibEspeak::Voice.new
      spec[:languages] = lang
      rc = LibEspeak.espeak_SetVoiceByProperties(spec)
    end
    raise Error, "espeak-ng: cannot select voice #{language.inspect}" unless rc == LibEspeak::EE_OK
  end

  # Takes ESPEAK_LOCK, selects the voice, and yields.
  def with_voice(language)
    ESPEAK_LOCK.synchronize do
      select_voice(language)
      yield
    end
  end

  # Transcribes one piece, draining all clauses. Defensive: a stray
  # terminator inside a piece would otherwise silently truncate output.
  # MAX_CLAUSES guards against an infinite loop from a buggy C library.
  def transcribe_piece(piece, mode)
    buf = FFI::MemoryPointer.from_string(piece)
    tp  = FFI::MemoryPointer.new(:pointer)
    tp.write_pointer(buf)

    clauses = []
    loop do
      clause = LibEspeak.espeak_TextToPhonemes(tp, LibEspeak::CHARS_UTF8, mode)
      break unless clause

      clauses << clause
      break if tp.read_pointer.null?

      raise Error, "espeak_TextToPhonemes: exceeded #{MAX_CLAUSES} clauses for #{piece.inspect}" \
        if clauses.size >= MAX_CLAUSES
    end

    clauses.join(' ').strip.force_encoding(Encoding::UTF_8)
  end

  # ---------------------------------------------------------------- input

  # Text as UTF-8: nil and other objects through to_s; US-ASCII and binary
  # strings, which say nothing of the characters beyond ASCII (files read
  # under LANG=C, binary reads), are read as UTF-8 bytes; strings in another
  # encoding are converted. Raises ArgumentError for bytes that are not
  # UTF-8 and for a NUL byte, at which espeak-ng would stop reading.
  # (The same as in the phonemizer gem.)
  def utf8(text)
    text = text.to_s
    text = case text.encoding
           when Encoding::UTF_8 then text
           when Encoding::US_ASCII, Encoding::BINARY then String.new(text, encoding: Encoding::UTF_8)
           else text.encode(Encoding::UTF_8)
           end
    raise ArgumentError, "text is not valid UTF-8: #{text.b.inspect[0, 60]}" unless text.valid_encoding?
    raise ArgumentError, "text contains a NUL byte: #{text.inspect[0, 60]}" if text.include?("\0")

    text
  rescue EncodingError => e
    raise ArgumentError, "text cannot be converted to UTF-8 (#{e.message})"
  end

  # The espeak-ng voice name: a String or a Symbol, never empty (espeak-ng
  # would silently use its default voice).
  def voice(language)
    name = language.to_s
    return name unless name.strip.empty?

    raise ArgumentError, "language must name an espeak-ng voice, got #{language.inspect}"
  end

  def validate_hyphens!(hyphens)
    return if HYPHEN_MODES.include?(hyphens)

    raise ArgumentError, "hyphens must be :split or :join, got #{hyphens.inspect}"
  end

  def validate_language_switch!(language_switch)
    return if LANGUAGE_SWITCH_MODES.include?(language_switch)

    raise ArgumentError,
          "language_switch must be :remove or :keep, got #{language_switch.inspect}"
  end

  # ---------------------------------------------------------------- CLI

  # Command-line entry point used by the phonemize_ffi executable.
  # Input, in order of precedence: --file PATH; a single argument naming an
  # existing regular file; text arguments (joined as one utterance); stdin
  # (one utterance per line) when it is not a TTY. Files and stdin are read
  # as UTF-8 whatever the locale. Errors are reported on stderr with exit
  # status 1, without a backtrace.
  def main(argv = ARGV)
    options = {
      language: DEFAULT_LANGUAGE,
      phone_sep: '',
      word_sep: ' ',
      strip_stress: true,
      language_switch: :remove
    }
    file = nil
    parser = cli_parser(options) { |path| file = path }
    parser.parse!(argv)

    if (text = cli_input(argv, file))
      cli_batch(text, options)
    elsif argv.empty?
      warn parser
      exit 1
    else
      puts phonemize(argv.join(' '), **options)
    end
  rescue OptionParser::ParseError, Error, ArgumentError, EncodingError, SystemCallError => e
    warn "#{File.basename($PROGRAM_NAME)}: #{e.message}"
    exit 1
  end

  # The text to read line by line, as UTF-8: the --file, stdin when it is
  # not a terminal, or a single argument naming an existing regular file.
  # nil otherwise (text arguments, or nothing to read).
  def cli_input(argv, file)
    if file
      File.read(file, encoding: Encoding::UTF_8)
    elsif argv.empty?
      $stdin.read.force_encoding(Encoding::UTF_8) unless $stdin.tty?
    elsif argv.size == 1 && File.file?(argv[0])
      File.read(argv[0], encoding: Encoding::UTF_8)
    end
  end

  # Phonemizes text line by line (blank lines skipped, lines stripped).
  # A line that is not UTF-8 is refused with its number.
  def cli_batch(text, options)
    lines = text.lines
    bad = lines.index { |line| !line.valid_encoding? }
    raise ArgumentError, "line #{bad + 1} is not valid UTF-8" if bad

    lines = lines.map(&:strip).reject(&:empty?)
    phonemize(lines, **options).each { |line| puts line } unless lines.empty?
  end

  def cli_parser(options, &on_file)
    require 'optparse'

    OptionParser.new do |o|
      o.banner = "Usage: #{File.basename($PROGRAM_NAME)} [options] [text | file]"
      o.on('-l', '--language LANG',
           "espeak voice (default: #{DEFAULT_LANGUAGE})") { |v| options[:language] = v }
      o.on('-p', '--phone-sep SEP',
           'separator between phones (default: none)') { |v| options[:phone_sep] = v }
      o.on('-w', '--word-sep SEP',
           'separator between words in one utterance (default: space)') { |v| options[:word_sep] = v }
      o.on('-s', '--[no-]strip-stress',
           'strip stress marks and liaison hyphens (default: yes)') { |v| options[:strip_stress] = v }
      o.on('-k', '--keep-language-switch',
           'keep inline (en)/(fr) language tags (default: remove)') { options[:language_switch] = :keep }
      o.on('--join-hyphens',
           'read a compound as one word (default: its parts apart)') { options[:hyphens] = :join }
      o.on('-f', '--file PATH', 'phonemize PATH line by line', &on_file)
      o.on('-v', '--version', 'show version') do
        puts VERSION
        exit
      end
      o.on('-h', '--help', 'show this help') do
        puts o
        exit
      end
    end
  end

  # Internals: callable from inside the module, not part of the public API.
  # The public constants are VERSION, Error, DEFAULT_LANGUAGE, DEFAULT_WORKERS
  # and MAX_CACHE_SIZE, as in the phonemizer gem.
  private_class_method :phonemize_batch, :transcribe_pieces, :split_punctuation,
                       :stitch, :post_process, :join_phones,
                       :select_voice, :with_voice, :transcribe_piece,
                       :utf8, :voice, :validate_language_switch!, :validate_hyphens!,
                       :cli_input, :cli_batch, :cli_parser
  private_constant :LANG_SWITCH, :NUMBER_MARK, :VOWEL_OR_H, :WORD_HYPHEN, :MARK, :PUNCT, :PUNCT_JOIN, :ONLY_PUNCT,
                   :HYPHEN_MODES, :LANGUAGE_SWITCH_MODES, :IPA_CACHE, :MAX_CLAUSES, :ESPEAK_LOCK,
                   :LibEspeak
end

# Executable mode guard: only runs when this file is invoked directly.
Phonemizer.main(ARGV) if $PROGRAM_NAME == __FILE__
