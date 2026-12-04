# frozen_string_literal: true

# Renders the native reference fixtures from the Ruby engine.
#
#   BUNDLE_GEMFILE=<plurimath>/Gemfile bundle exec ruby \
#     scripts/render-reference-fixtures.rb --gem <plurimath> [--check] [NAME ...]
#
# The fixtures under tests/ record what the Ruby engine answers for inputs
# that never change. This script keeps every committed input — the text, the
# notation, the common model, the formatter options — and re-renders what the
# oracle checkout answers for it today: the common model, every writer string,
# every refusal class and message. A fixture therefore describes the Ruby
# version the native build is pinned to, and a Ruby behaviour change shows up
# here as a diff to review, never as a silent drift.
#
# With --check nothing is written and the exit status says whether each
# committed fixture is what the oracle answers today, provenance aside: the
# interpreter and the commit that wrote a file are that file's record, not
# the oracle's answers.
#
# The oracle must be a git checkout of plurimath loaded from its own bundle,
# so the provenance names the commit that ran:
#
#   BUNDLE_GEMFILE=<plurimath>/Gemfile bundle exec ruby \
#     scripts/render-reference-fixtures.rb --gem <plurimath>

require "digest"
require "json"
require "open3"
require "stringio"
require "zlib"

module ReferenceFixtures
  TESTS = File.expand_path("../tests", __dir__)
  CORPUS = File.join(TESTS, "corpus")
  GENERATOR = "scripts/render-reference-fixtures.rb"
  USAGE = "usage: scripts/render-reference-fixtures.rb --gem PATH [--check] [NAME ...]"

  class Error < StandardError; end

  # The keys that record who wrote a file rather than what the oracle
  # answered; stripped wherever they appear before a committed fixture is
  # compared with what the oracle answers today.
  PROVENANCE = %w[
    source_ruby ruby ruby_runtime xml_engine source ruby_head producer runtime source_head rendered
  ].freeze

  module_function

  def run(argv)
    options = parse_args(argv)
    gem_dir = File.realpath(options[:gem])
    require "plurimath"
    assert_oracle!(gem_dir)
    record = provenance(gem_dir)

    unknown = options[:names] - FIXTURES.keys - GENERATIONS.keys
    raise Error, "no fixture or corpus is named #{unknown.map(&:inspect).join(', ')}" unless unknown.empty?

    failed = 0
    entries = {}
    FIXTURES.each do |name, fixture|
      next unless selected?(options[:names], name)

      path = File.join(TESTS, name)
      # A renderer answers into the document it is handed, so the committed
      # one is parsed twice: once to keep, once to answer.
      committed = JSON.parse(File.read(path))
      document = fixture[:render].call(JSON.parse(File.read(path)), record)
      if options[:check]
        left = text(comparable(committed))
        right = text(comparable(document))
        if left == right
          next puts("  OK    tests/#{name}") if guards(name, record, true)

          failed += 1
          next
        end

        failed += 1
        puts "  FAIL  tests/#{name}"
        warn "        #{first_difference(comparable(committed), comparable(document))}"
      else
        File.write(path, text(document))
        puts "  wrote tests/#{name}"
        guards(name, record, false)
      end
    end
    GENERATIONS.each do |name, generation|
      next unless selected?(options[:names], name)

      path = generation_path(name, record)
      label = "tests/corpus/#{File.basename(path)}"
      document = generation[:render].call(read_gzip(File.join(CORPUS, "#{name}.json.gz")), record)
      document["rendered"] = rendered(record, name)
      json = text(document)
      if options[:check]
        if File.file?(path) && text(comparable(read_gzip(path))) == text(comparable(document))
          next puts("  OK    #{label}")
        end

        failed += 1
        puts "  FAIL  #{label}#{' (missing)' unless File.file?(path)}"
        warn "        #{first_difference(comparable(read_gzip(path)), comparable(document))}" if File.file?(path)
      else
        packed = gzip(json)
        File.binwrite(path, packed)
        entries[File.basename(path)] = {
          "sha256" => Digest::SHA256.hexdigest(packed),
          "uncompressed_sha256" => Digest::SHA256.hexdigest(json),
          "bytes" => packed.bytesize,
          "rendered_by" => GENERATOR,
          "oracle_commit" => record[:commit],
        }
        puts "  wrote #{label}"
      end
    end
    unless options[:check] || entries.empty?
      manifest = JSON.parse(File.read(File.join(CORPUS, "provenance.json")))
      manifest["files"] = manifest["files"].merge(entries)
      File.write(File.join(CORPUS, "provenance.json"), text(manifest))
      puts "  wrote tests/corpus/provenance.json"
    end
    puts "  left out as derived state: #{derived.uniq.join(', ')}" unless derived.empty?
    flips.first(60).each { |flip| puts "  FLIPPED #{flip}" }
    puts "  ... #{flips.size - 60} more flipped rows" if flips.size > 60
    failed.zero?
  end

  def selected?(names, name)
    names.empty? || names.include?(name)
  end

  def text(value)
    "#{JSON.pretty_generate(value)}\n"
  end

  def comparable(value)
    case value
    when Hash
      value.reject { |key, _| PROVENANCE.include?(key) }.to_h { |key, item| [key, comparable(item)] }
    when Array then value.map { |item| comparable(item) }
    else value
    end
  end

  def first_difference(left, right, trail = "")
    if left.is_a?(Hash) && right.is_a?(Hash) && left.keys == right.keys
      left.each do |key, item|
        next if text(comparable(item)) == text(comparable(right[key]))

        return first_difference(item, right[key], "#{trail}/#{key}")
      end
    elsif left.is_a?(Array) && right.is_a?(Array) && left.size == right.size
      left.each_with_index do |item, index|
        next if text(comparable(item)) == text(comparable(right[index]))

        return first_difference(item, right[index], "#{trail}[#{index}]")
      end
    end
    "#{trail.empty? ? '(root)' : trail}: committed #{text(comparable(left))[0, 160].inspect} " \
      "vs oracle #{text(comparable(right))[0, 160].inspect}"
  end

  def provenance(gem_dir)
    commit, _, status = Open3.capture3("git", "-C", gem_dir, "rev-parse", "HEAD")
    raise Error, "cannot read the oracle commit" unless status.success?

    {
      commit: commit.strip,
      version: Plurimath::VERSION,
      runtime: RUBY_DESCRIPTION,
      xml_engine: Plurimath.xml_engine.name,
      generator_sha256: Digest::SHA256.file(__FILE__).hexdigest,
    }
  end

  def assert_oracle!(gem_dir)
    status = Open3.capture3("git", "-C", gem_dir, "rev-parse", "HEAD")[2]
    unless status.success?
      raise Error, "#{gem_dir} is not a git checkout; the provenance must name the commit that ran"
    end

    # Every plurimath feature must resolve to the oracle: under another
    # checkout's bundle Bundler unshifts that gem's lib ahead of -I, and a
    # mixed load would record one commit while running another's code.
    first = $LOAD_PATH.find { |dir| File.file?(File.join(dir, "plurimath.rb")) }
    return if first && File.expand_path(first).start_with?("#{gem_dir}/")

    raise Error, "the bundle resolves plurimath from #{first.inspect}, not #{gem_dir}/lib; " \
                 "run with BUNDLE_GEMFILE=#{gem_dir}/Gemfile"
  end

  def parse_args(argv)
    options = { gem: nil, check: false, names: [] }
    until argv.empty?
      arg = argv.shift
      case arg
      when "--gem" then options[:gem] = argv.shift
      when "--check" then options[:check] = true
      when "--help" then puts USAGE
      when /\A--/ then raise Error, "unknown argument #{arg.inspect}; #{USAGE}"
      else options[:names] << arg
      end
    end
    raise Error, "the oracle is required; #{USAGE}" unless options[:gem]

    options
  end

  # -- the common model -------------------------------------------------------------

  # The wire every native `from_model` reads: a node's class name under
  # Math:: and its variables by name in sorted order, the surface the native
  # layout mirrors. Symbols travel as strings.
  #
  # A variable that holds an object outside the wire's value domain is the
  # node's derived state, not its model — `Math::Function::Unitsml` keeps the
  # parsed form of its text that way ("only the text and the input string are
  # mapped"). It is left out and reported, never stringified.
  def dump_model(value)
    case value
    when Plurimath::Math::Core
      fields = value.variables.sort.filter_map do |ivar|
        field = value.get(ivar)
        unless wire_value?(field)
          derived << "#{value.class.name}##{ivar}"
          next
        end
        [ivar.to_s.delete("@"), dump_model(field)]
      end
      { "class" => value.class.name.delete_prefix("Plurimath::"), "fields" => fields.to_h }
    when Array then value.map { |item| dump_model(item) }
    when Hash then value.to_h { |key, item| [dump_model(key), dump_model(item)] }
    when Symbol then value.to_s
    when String, Integer, Float, true, false, nil then value
    else raise Error, "#{value.class} is not a wire value (#{value.inspect[0, 80]})"
    end
  end

  def wire_value?(value)
    value.is_a?(Plurimath::Math::Core) || value.is_a?(Array) || value.is_a?(Hash) ||
      value.is_a?(String) || value.is_a?(Symbol) || value.is_a?(Numeric) ||
      [true, false, nil].include?(value)
  end

  def derived
    @derived ||= []
  end

  # The Ruby half of `from_model`: the node is allocated and every recorded
  # variable is set through Core#set, so no constructor argument is invented.
  def load_model(model)
    node = Plurimath.const_get(model.fetch("class")).allocate
    model.fetch("fields").each { |name, value| node.set(:"@#{name}", load_value(value)) }
    node
  end

  def load_value(value)
    case value
    when Hash
      if value.key?("class") && value.key?("fields") then load_model(value)
      else value.to_h { |key, item| [key.to_sym, load_value(item)] }
      end
    when Array then value.map { |item| load_value(item) }
    else value
    end
  end

  # -- writers ----------------------------------------------------------------------

  # One writer call, as the native `write(fmt)` reports it: the string, or
  # the error class and message the native must surface as its source. A
  # cause is recorded where the fixture records one.
  def write(formula, format, cause: false, **options)
    { "output" => formula.public_send(:"to_#{format}", **options) }
  rescue StandardError => e
    error = { "class" => e.class.name, "message" => e.message }
    error["cause_class"] = e.cause.class.name if cause && e.cause
    { "error" => error }
  end

  # A parse refusal, as the PMA fixture records it: the class, the first 300
  # characters of the message, and the structured fields a parser error may
  # carry (a plain ParseError carries none).
  def refusal_record(error)
    {
      "error" => error.class.name,
      "message" => error.message[0, 300],
      "cause" => error.cause&.class&.name,
      "category" => error.class.method_defined?(:category) ? error.category : nil,
      "byte_offset" => error.class.method_defined?(:byte_offset) ? error.byte_offset : nil,
    }
  end

  # The formatter a `formatterOptions` object names, as the native decodes
  # it: the `standard` profile is Formatter::Standard and the `base` profile
  # is NumberFormatter; the option keys are already in their snake_case
  # spelling, and the gem reads symbol keys.
  def formatter_for(options)
    profile = options["profile"] || "standard"
    case profile
    when "standard"
      Plurimath::Formatter::Standard.new(
        locale: options["locale"] || "en",
        string_format: options["stringFormat"],
        options: symbolize(options["options"]),
        precision: options["precision"],
      )
    when "base"
      # The keyword for the override symbols was renamed between the Ruby
      # versions a fixture may be regenerated from (`localizer_symbols` in
      # 0.11, `symbols` from 0.12); the oracle's own signature decides, and a
      # nil is left to the default it names.
      accepted = Plurimath::NumberFormatter.instance_method(:initialize).parameters.map(&:last)
      keywords = {
        localize_number: options["localizeNumber"],
        precision: options["precision"],
        authority: options["authority"],
        format: options["format"],
        (accepted.include?(:symbols) ? :symbols : :localizer_symbols) => symbolize(options["localizerSymbols"]),
      }
      Plurimath::NumberFormatter.new(
        options["locale"] || "en",
        **keywords.select { |key, value| accepted.include?(key) && !value.nil? },
      )
    else
      raise Error, "formatterOptions.profile must be standard or base, not #{profile.inspect}"
    end
  end

  def symbolize(value)
    case value
    when Hash then value.to_h { |key, item| [key.to_sym, symbolize(item)] }
    when Array then value.map { |item| symbolize(item) }
    else value
    end
  end

  # -- corpus generations -----------------------------------------------------------

  # The sealed corpus under tests/corpus is never rewritten. A generation
  # takes the committed inputs — every case object and id, verbatim — and has
  # the oracle answer them into a new file beside the sealed one, named for
  # the Ruby version that answered; provenance.json records its bytes. A
  # consumer holds its native build to the generation it names.
  CORPUS_WRITER_KEYS = {
    "splitOnLinebreak" => :split_on_linebreak,
    "unaryFunctionSpacing" => :unary_function_spacing,
    "displayStyle" => :display_style,
    "intent" => :intent,
  }.freeze

  def generation_path(name, record)
    File.join(CORPUS, "#{name}.ruby-#{record[:version]}.json.gz")
  end

  def read_gzip(path)
    Zlib::GzipReader.open(path) { |reader| JSON.parse(reader.read) }
  end

  # A fixed mtime and the best compression: the same document is the same
  # bytes on every run, which is what a recorded digest needs.
  def gzip(json)
    io = StringIO.new
    Zlib::GzipWriter.wrap(io, Zlib::BEST_COMPRESSION) do |writer|
      writer.mtime = 0
      writer.write(json)
    end
    io.string
  end

  def rendered(record, name)
    {
      "by" => GENERATOR,
      "inputs" => "#{name}.json.gz",
      "oracle_commit" => record[:commit],
      "oracle_version" => record[:version],
      "runtime" => record[:runtime],
      "xml_engine" => record[:xml_engine],
    }
  end

  # The formula a corpus case names: a committed model, or its text in its
  # notation under its parse options. The corpus names the notation as the
  # ports do (`unicodemath`); the gem's parse type for it is `unicode`.
  PARSE_TYPES = { "unicodemath" => "unicode" }.freeze

  def parse_type(name)
    PARSE_TYPES.fetch(name, name)
  end

  def corpus_formula(kase)
    source = kase["input"]
    if source.key?("model") then load_model(source["model"])
    else Plurimath::Math.parse(source["text"], parse_type(source["format"]), **symbolize(kase.fetch("parseOptions", {})))
    end
  end

  # The oracle's answer, with the phase a refusal rose in — the phase the
  # sealed corpus records as `raisedIn`.
  def corpus_answer(kase, format)
    options = kase.fetch("options", {}).to_h { |key, value| [CORPUS_WRITER_KEYS.fetch(key, key.to_sym), value] }
    formula = begin
      corpus_formula(kase)
    rescue StandardError => e
      return refusal(e, e.instance_of?(Plurimath::Math::ParseError) ? "parse" : "options")
    end
    answer = write(formula, format, **options)
    answer["error"]["raised_in"] = "render" if answer.key?("error")
    answer
  end

  def refusal(error, phase)
    { "error" => { "class" => error.class.name, "message" => error.message, "raised_in" => phase } }
  end

  # A case expects its string or names the class it raises. The oracle's
  # answer is recorded either way; a row that flips from one kind to the
  # other is reported, because that is a behaviour change to review.
  def render_corpus_row(kase, format)
    answer = corpus_answer(kase, format)
    error = answer["error"]
    if error.nil?
      if kase.key?("raises")
        (flips << "#{kase['id']}@#{format}: raised #{kase['raises']}, renders now")
        kase.delete("raises")
        kase.delete("raisedIn")
      end
      kase["expected"] = answer["output"]
      return
    end
    if kase.key?("expected")
      flips << "#{kase['id']}@#{format}: rendered, raises #{error['class']} now"
      kase.delete("expected")
    end
    kase["raises"] = error["class"]
    kase["raisedIn"] = error["raised_in"]
  end

  def flips
    @flips ||= []
  end

  def negative_refusals
    document = JSON.parse(File.read(File.join(TESTS, "fixtures", "parser-negative23-public-ruby.json")))
    document["rows"].to_h { |row| [row["id"], row.dig("parse_error", "class")] }
  end

  def render_parser_job(job, refusals)
    options = symbolize(job.fetch("options", {}))
    notation = parse_type(job["format"])
    if job.key?("model")
      job["model"] = dump_model(Plurimath::Math.parse(job["input"], notation, **options))
      return
    end
    begin
      Plurimath::Math.parse(job["input"], notation, **options)
    rescue Plurimath::Math::ParseError => e
      recorded = refusals.fetch(job["id"]) { raise Error, "parser job #{job['id'].inspect} refuses but is in no negative reference" }
      return if e.class.name == recorded

      raise Error, "parser job #{job['id'].inspect} refuses with #{e.class.name}; the negative reference records #{recorded}"
    end
    raise Error, "parser job #{job['id'].inspect} parses now; the job needs a model"
  end

  GENERATIONS = {
    "writer-reference-2928" => {
      render: lambda { |doc, _record|
        doc["rows"].each { |row| render_corpus_row(row["case"], row["output_format"]) }
        doc
      },
    }.freeze,
    "ruby-full-text-oracle" => {
      render: lambda { |doc, _record|
        doc["rows"].each do |row|
          formula = load_model(row.fetch("parsed_model"))
          row["writers"] = row["writers"].to_h do |format, _|
            [format, write(formula, format).fetch("output") do |error|
              raise Error, "text oracle #{row['id'].inspect} refuses #{format}: #{error.inspect[0, 120]}"
            end]
          end
        end
        doc
      },
    }.freeze,
    "parser-jobs" => {
      render: lambda { |doc, _record|
        refusals = negative_refusals
        doc["jobs"].each { |job| render_parser_job(job, refusals) }
        doc
      },
    }.freeze,
  }.freeze

  # -- digest guards ----------------------------------------------------------------

  # The records that pin a fixture's bytes move with the fixture they name:
  # a rewritten fixture has its digest, and the oracle that answered, recorded.
  GUARDS = {
    "tests/final-api-provenance.json" => lambda { |doc, name, record, digest|
      entry = doc["fixtures"].find { |fixture| fixture["destination"] == "tests/#{name}" }
      return doc unless entry

      entry["sha256"] = digest
      entry["ruby_source_commit"] = record[:commit]
      doc
    },
    "features/pma-v1.json" => lambda { |doc, name, record, digest|
      return doc unless doc.dig("source_reference", "path") == "tests/#{name}"

      reference = doc["source_reference"]
      reference["sha256"] = digest
      reference["ruby_source_commit"] = record[:commit]
      reference["ruby_runtime"] = RUBY_VERSION
      doc
    },
  }.freeze

  def guards(name, record, check)
    digest = Digest::SHA256.file(File.join(TESTS, name)).hexdigest
    GUARDS.all? do |path, update|
      full = File.join(File.dirname(TESTS), path)
      before = File.read(full)
      answered = update.call(JSON.parse(before), name, record, digest)
      if check
        next true if text(comparable(answered)) == text(comparable(JSON.parse(before)))

        puts "  FAIL  #{path}: does not record tests/#{name} as committed"
        next false
      end
      after = text(answered)
      next true if after == before

      File.write(full, after)
      puts "  wrote #{path}"
      true
    end
  end

  # -- the typed value tree ---------------------------------------------------------

  # `plurimath.ruby-values/1`: a tree that keeps the Ruby kinds the common
  # model folds — a Symbol against a String, an Integer against a String, a
  # symbol key against a string key. A node's fields are in the order its
  # class declares them (Core#variables), the order the tree records.
  def load_typed(tree)
    kind, value = tree
    case kind
    when "node"
      node = Plurimath.const_get(value).allocate
      tree[2].each { |name, field| node.set(:"@#{name}", load_typed(field)) }
      node
    when "array" then value.map { |item| load_typed(item) }
    when "hash" then value.to_h { |key, item| [load_typed(key), load_typed(item)] }
    when "string" then value
    when "symbol" then value.to_sym
    when "bool" then value
    when "integer" then Integer(value)
    when "nil" then nil
    else raise Error, "no typed value of kind #{kind.inspect}"
    end
  end

  def dump_typed(value)
    case value
    when Plurimath::Math::Core
      ["node", value.class.name.delete_prefix("Plurimath::"),
       value.variables.map { |ivar| [ivar.to_s.delete("@"), dump_typed(value.get(ivar))] }]
    when Array then ["array", value.map { |item| dump_typed(item) }]
    when Hash then ["hash", value.map { |key, item| [dump_typed(key), dump_typed(item)] }]
    when String then ["string", value]
    when Symbol then ["symbol", value.to_s]
    when true, false then ["bool", value]
    when Integer then ["integer", value.to_s]
    when nil then ["nil"]
    else raise Error, "no typed kind for #{value.class}"
    end
  end

  # Who encoded a typed tree: this script's typed-value-tree section, at the
  # oracle that answered. The digest covers that section alone, so a change
  # elsewhere in this script is not a change of the codec.
  def typed_producer(record)
    {
      "implementation" => "plurimath-ruby",
      "source_commit" => record[:commit],
      "runtime" => record[:runtime],
      "codec_sha256" => codec_sha256,
      "identity" => "typed-value-tree; object identity is not represented",
    }
  end

  def codec_sha256
    section = File.read(__FILE__)[/^  # -- the typed value tree .*?^  # -- the fixtures /m]
    raise Error, "the typed value tree section of this script was not found" unless section

    Digest::SHA256.hexdigest(section)
  end

  # -- the fixtures -----------------------------------------------------------------

  # Names the oracle that answered: the commit, the interpreter, the engine.
  def attribute(doc, record, commit_key, runtime_key: "ruby", engine_key: "xml_engine")
    doc[commit_key] = record[:commit]
    doc[runtime_key] = record[:runtime] if runtime_key
    doc[engine_key] = record[:xml_engine] if engine_key
  end

  # A parsed row: the model the source parses to, and what each writer
  # answers for it. The committed writer set and its order are kept.
  def render_parsed(row, writers: "writers", model: "model", format: row["format"])
    formula = Plurimath::Math.parse(row["input"], format)
    row[model] = dump_model(formula)
    row[writers] = row[writers].to_h { |format, expected| [format, replay(formula, format, expected)] }
  end

  # A constructed row (`from_model`): the committed model is the input.
  def render_constructed(row, writers: "writers", **options)
    formula = load_model(row["model"])
    row[writers] = row[writers].to_h { |format, expected| [format, replay(formula, format, expected, **options)] }
  end

  # Re-answers one writer in the shape the fixture records it: a bare string
  # where the fixture holds one, the output/error envelope where it holds
  # one. A refusal is never written where the fixture holds a string.
  def replay(formula, format, expected, **options)
    answer = write(formula, format, **options)
    return answer if expected.is_a?(Hash)

    answer.fetch("output") { raise Error, "#{format} refused: #{answer["error"].inspect}" }
  end

  FIXTURES = {
    "facade-reference.json" => {
      render: lambda { |doc, record|
        attribute(doc, record, "source_ruby")
        %w[rows unseen_unary_rows].each { |key| doc[key].each { |row| render_parsed(row) } }
        doc
      },
    }.freeze,
    "pma-core-reference.json" => {
      render: lambda { |doc, record|
        doc["plurimath"] = record[:commit]
        doc["ruby"] = RUBY_VERSION
        doc["rows"].each do |row|
          unless row.key?("model")
            begin
              Plurimath::Math.parse(row["input"], "pma")
            rescue Plurimath::Math::ParseError => e
              row["refusal"] = refusal_record(e)
              next
            end
            raise Error, "pma row #{row['id'].inspect} is accepted now; the row needs a model"
          end
          render_parsed(row, format: "pma")
        end
        doc
      },
    }.freeze,
    "font-styles-reference.json" => {
      render: lambda { |doc, record|
        attribute(doc, record, "source")
        doc["rows"].each { |row| render_constructed(row) }
        doc
      },
    }.freeze,
    "formatter-reference.json" => {
      render: lambda { |doc, record|
        attribute(doc, record, "ruby_head")
        doc["profile"] = "actual-Ruby#{record[:commit][0, 4]}-Standard-#{doc['cases'].size}/1"
        doc["cases"].each do |kase|
          render_constructed(kase, writers: "expected", formatter: formatter_for(kase["formatterOptions"]))
        end
        doc
      },
    }.freeze,
    "formatter-context-reference.json" => {
      render: lambda { |doc, record|
        attribute(doc, record, "ruby_head")
        doc["profile"] = "currentRuby-formatter-contexts#{doc['cases'].size}/1"
        doc["cases"].each do |kase|
          render_constructed(kase, formatter: formatter_for(kase["formatterOptions"]), cause: true)
        end
        doc
      },
    }.freeze,
    # The typed rows come in collision pairs: the same tree with a kind the
    # common model folds (a symbol key against a string key). The tree is the
    # input; it is decoded, re-encoded as a check, and answered.
    "source-values-reference.json" => {
      render: lambda { |doc, record|
        doc["producer"] = typed_producer(record)
        doc["rows"].each do |row|
          formula = load_typed(row["document"]["root"])
          row["document"]["producer"] = doc["producer"]
          row["document"]["root"] = dump_typed(formula)
          row["canonical"] = dump_model(formula)
          row["writers"] = row["writers"].to_h { |format, _| [format, write(formula, format)] }
        end
        doc
      },
    }.freeze,
    "typed-formatter-reference.json" => {
      render: lambda { |doc, record|
        doc["source_head"] = record[:commit]
        doc["runtime"] = record[:runtime]
        doc["rows"].each do |row|
          formula = load_typed(row["document"]["root"])
          row["document"]["producer"] = typed_producer(record)
          row["document"]["root"] = dump_typed(formula)
          row["writers"] = row["writers"].to_h do |format, _|
            [format, write(formula, format, cause: true, formatter: formatter_for(row["formatter_options"]))]
          end
        end
        doc
      },
    }.freeze,
  }.freeze
end

if $PROGRAM_NAME == __FILE__
  begin
    exit(ReferenceFixtures.run(ARGV) ? 0 : 1)
  rescue ReferenceFixtures::Error => e
    warn "render-reference-fixtures: #{e.message}"
    exit 1
  end
end
