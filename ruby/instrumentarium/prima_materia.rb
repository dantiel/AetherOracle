# frozen_string_literal: true
require_relative '../oracle/oracle'
require_relative '../config'

# Define Boolean type for schema compatibility
Boolean = TrueClass
Number = Numeric

# Ruby type (class or symbol) -> JSON Schema type name.
# The DeepSeek/OpenAI function-calling schema only accepts the JSON Schema
# vocabulary: object, array, string, integer, number, boolean, null.
RUBY_TYPE_TO_JSON_TYPE = {
  Hash      => 'object',
  Array     => 'array',
  String    => 'string',
  Symbol    => 'string',
  Integer   => 'integer',
  Float     => 'number',
  Numeric   => 'number',
  TrueClass  => 'boolean',
  FalseClass => 'boolean',
  NilClass   => 'null'
}.freeze

# Prima Materia - The First Matter from which all tools are formed
# Hermetic tool execution system with selective debug logging and argument truncation
class PrimaMateria
  # Tool definition structure
  Tool = Struct.new *%i{name description params returns timeout history_priority implementation}

  def initialize
    @tools = {}
  end

  attr_reader :tools

  def reject(*tool_names)
    # Create a new PrimaMateria instance with filtered tools
    filtered_prima = PrimaMateria.new

    # Add only the tools that are NOT in the reject list
    @tools.each do |name, tool|
      next if tool_names.include? name

      filtered_prima.add_instrument(name,
                                    desc:    tool.description,
                                    params:  tool.params,
                                    returns: tool.returns,
                                    &tool.implementation)
    end

    filtered_prima
  end


  def select(*tool_names)
    # Create a new PrimaMateria instance keeping ONLY the named tools
    filtered_prima = PrimaMateria.new
    names = tool_names.map(&:to_sym)

    @tools.each do |name, tool|
      next unless names.include? name

      filtered_prima.add_instrument(name,
                                    desc:    tool.description,
                                    params:  tool.params,
                                    returns: tool.returns,
                                    &tool.implementation)
    end

    filtered_prima
  end


  # Merge tools from another PrimaMateria instance (destructive)
  def merge_tools!(other_prima)
    other_prima.tools.each do |name, tool|
      @tools[name] = tool
      # Define the method dynamically for the merged tool
      define_singleton_method name do |*args, **kwargs|
        tool_name = name.to_s
        tool_spec = @tools[name]

        # Convert args to kwargs for validation
        actual_kwargs = args.empty? ? kwargs : {}
        if args.any? && tool_spec.params.keys.any?
          # Map positional args to named parameters
          param_names = tool_spec.params.keys
          args.each_with_index do |arg, index|
            actual_kwargs[param_names[index]] = arg if index < param_names.size
          end
          actual_kwargs.merge! kwargs
        else
          actual_kwargs = kwargs
        end

        # Apply default values
        tool_spec.params.each do |param_name, param_spec|
          unless param_spec.is_a?(Hash) && param_spec.key?(:default) && !actual_kwargs.key?(param_name)
            next
          end

          actual_kwargs[param_name] = param_spec[:default]
        end

        # Validate parameters against tool specification
        validated_kwargs = {}
        tool_spec.params.each do |param_name, param_spec|
          value = actual_kwargs[param_name]

          # Custom pre-validation normalisation (e.g. coerce a scalar line range
          # into a 2-element array). The normalised value is written back so the
          # implementation and the audit trail both observe the canonical form.
          if param_spec.is_a?(Hash) && param_spec[:normalize].respond_to?(:call)
            value = param_spec[:normalize].call(value)
            actual_kwargs[param_name] = value
          end

          # Check required parameters
          if param_spec.is_a?(Hash) && param_spec[:required] && !actual_kwargs.key?(param_name)
            raise ArgumentError, "missing required parameter: #{param_name}"
          end

          # Skip validation for missing optional parameters
          next unless actual_kwargs.key? param_name

          # An optional parameter explicitly passed as nil means "not provided"
          # (e.g. read_file(range: nil)). Treat it as absent rather than raising
          # a spurious "must be an Array" ArgumentError.
          if value.nil? && !(param_spec.is_a?(Hash) && param_spec[:required])
            validated_kwargs[param_name] = nil
            next
          end

          # Type validation
          if param_spec.is_a?(Hash) && param_spec[:type]
            validate_type param_name, value, param_spec[:type]
          end

          # Range validation for numbers
          if param_spec.is_a?(Hash) && value.is_a?(Numeric)
            validate_range param_name, value, param_spec
          end

          # String length validation
          if param_spec.is_a?(Hash) && value.is_a?(String)
            validate_string_length param_name, value, param_spec
          end

          # Array validation
          if param_spec.is_a?(Hash) && value.is_a?(Array)
            validate_array param_name, value,
                           param_spec
          end

          # Enum validation
          if param_spec.is_a?(Hash) && param_spec[:enum]
            validate_enum param_name, value, param_spec[:enum]
          end

          validated_kwargs[param_name] = value
        end

        # Validate forbidden parameters from SCHEMA
        schema_entry = schema[tool_name] || schema[tool_aliases.key(tool_name)]
        if schema_entry
          forbidden_params = schema_entry[:forbid].map(&:to_sym)
          forbidden_present = forbidden_params & actual_kwargs.keys
          unless forbidden_present.empty?
            raise ArgumentError, "forbidden parameters present: #{forbidden_present.join ', '}"
          end
        end

        tool_spec.implementation.call(**validated_kwargs)
      end
    end
    self
  end


  # Create a copy of tool definitions for reuse
  def clone_tools
    cloned = PrimaMateria.new
    @tools.each do |name, tool|
      cloned.add_instrument(name,
                            desc:    tool.description,
                            params:  tool.params,
                            returns: tool.returns,
                            &tool.implementation)
    end
    cloned
  end


  # Merge tools from another PrimaMateria instance (non-destructive version)
  def merge_tools(other_prima)
    merged = PrimaMateria.new
    # First add our own tools
    @tools.each do |name, tool|
      merged.add_instrument(name,
                            desc:    tool.description,
                            params:  tool.params,
                            returns: tool.returns,
                            &tool.implementation)
    end
    # Then add tools from the other prima (overwriting if needed)
    other_prima.tools.each do |name, tool|
      merged.add_instrument(name,
                            desc:    tool.description,
                            params:  tool.params,
                            returns: tool.returns,
                            &tool.implementation)
    end
    merged
  end


  # Add instrument with validation schema integration
  def add_instrument(name,
                     desc: '',
                     description: '',
                     params: {},
                     returns: {},
                     timeout: nil,
                     history_priority: 1,
                     &implementation)
    # Use desc parameter if provided, otherwise fall back to description
    tool_description = desc.empty? ? description : desc

    @tools[name] = Tool.new(
      name,
      tool_description,
      params,
      returns,
      timeout,
      history_priority,
      implementation
    )
    # Define the method dynamically with comprehensive validation
    define_singleton_method name do |*args, **kwargs|
      tool_name = name.to_s
      tool_spec = @tools[name]

      # Convert args to kwargs for validation
      actual_kwargs = args.empty? ? kwargs : {}
      if args.any? && tool_spec.params.keys.any?
        # Map positional args to named parameters
        param_names = tool_spec.params.keys
        args.each_with_index do |arg, index|
          actual_kwargs[param_names[index]] = arg if index < param_names.size
        end
        actual_kwargs.merge! kwargs
      else
        actual_kwargs = kwargs
      end

      # Apply default values
      tool_spec.params.each do |param_name, param_spec|
        unless param_spec.is_a?(Hash) && param_spec.key?(:default) && !actual_kwargs.key?(param_name)
          next
        end

        actual_kwargs[param_name] = param_spec[:default]
      end

      # Validate parameters against tool specification
      validated_kwargs = {}
      tool_spec.params.each do |param_name, param_spec|
        value = actual_kwargs[param_name]
      
        # Custom pre-validation normalisation (e.g. coerce a scalar line range
        # into a 2-element array). The normalised value is written back so the
        # implementation and the audit trail both observe the canonical form.
        if param_spec.is_a?(Hash) && param_spec[:normalize].respond_to?(:call)
          value = param_spec[:normalize].call(value)
          actual_kwargs[param_name] = value
        end
      
        # Check required parameters
        if param_spec.is_a?(Hash) && param_spec[:required] && !actual_kwargs.key?(param_name)
          raise ArgumentError, "missing required parameter: #{param_name}"
        end
      
        # Skip validation for missing optional parameters
        next unless actual_kwargs.key? param_name
      
        # An optional parameter explicitly passed as nil means "not provided"
        # (e.g. read_file(range: nil)). Treat it as absent rather than raising
        # a spurious "must be an Array" ArgumentError.
        if value.nil? && !(param_spec.is_a?(Hash) && param_spec[:required])
          validated_kwargs[param_name] = nil
          next
        end

        # Type validation
        if param_spec.is_a?(Hash) && param_spec[:type]
          validate_type param_name, value, param_spec[:type]
        end

        # Range validation for numbers
        if param_spec.is_a?(Hash) && value.is_a?(Numeric)
          validate_range param_name, value, param_spec
        end

        # String length validation
        if param_spec.is_a?(Hash) && value.is_a?(String)
          validate_string_length param_name, value, param_spec
        end

        # Array validation
        validate_array param_name, value, param_spec if param_spec.is_a?(Hash) && value.is_a?(Array)

        # Enum validation
        if param_spec.is_a?(Hash) && param_spec[:enum]
          validate_enum param_name, value, param_spec[:enum]
        end

        validated_kwargs[param_name] = value
      end

      # Validate forbidden parameters from SCHEMA
      schema_entry = schema[tool_name] || schema[tool_aliases.key(tool_name)]
      if schema_entry
        forbidden_params = schema_entry[:forbid].map(&:to_sym)
        forbidden_present = forbidden_params & actual_kwargs.keys
        unless forbidden_present.empty?
          raise ArgumentError, "forbidden parameters present: #{forbidden_present.join ', '}"
        end
      end

      tool_spec.implementation.call(**validated_kwargs)
    end
  end


  # Type validation helper
  # Type validation helper
  def validate_type(param_name, value, expected_type)
    case expected_type.to_s
    when 'String', 'string'
      raise ArgumentError, "#{param_name} must be a String" unless value.is_a? String
    when 'Integer', 'integer'
      raise ArgumentError, "#{param_name} must be an Integer" unless value.is_a? Integer
    when 'Number', 'number', 'Numeric'
      raise ArgumentError, "#{param_name} must be a Number" unless value.is_a? Numeric
    when 'Boolean', 'boolean'
      raise ArgumentError, "#{param_name} must be a Boolean" unless [true, false].include? value
    when 'Array', 'array'
      raise ArgumentError, "#{param_name} must be an Array" unless value.is_a? Array
    when 'Object', 'object', 'Hash'
      raise ArgumentError, "#{param_name} must be an Object/Hash" unless value.is_a? Hash
    end
  end


  # Range validation helper
  def validate_range(param_name, value, param_spec)
    if param_spec[:minimum] && value < param_spec[:minimum]
      raise ArgumentError, "#{param_name} must be >= #{param_spec[:minimum]}"
    end
    return unless param_spec[:maximum] && value > param_spec[:maximum]

    raise ArgumentError, "#{param_name} must be <= #{param_spec[:maximum]}"
  end


  # String length validation helper
  def validate_string_length(param_name, value, param_spec)
    if param_spec[:minLength] && value.length < param_spec[:minLength]
      raise ArgumentError, "#{param_name} must be at least #{param_spec[:minLength]} characters"
    end
    return unless param_spec[:maxLength] && value.length > param_spec[:maxLength]

    raise ArgumentError, "#{param_name} must be at most #{param_spec[:maxLength]} characters"
  end


  # Array validation helper
  def validate_array(param_name, value, param_spec)
    if param_spec[:minItems] && value.size < param_spec[:minItems]
      raise ArgumentError, "#{param_name} must have at least #{param_spec[:minItems]} items"
    end
    if param_spec[:maxItems] && value.size > param_spec[:maxItems]
      raise ArgumentError, "#{param_name} must have at most #{param_spec[:maxItems]} items"
    end

    # Validate array item types if specified
    return unless param_spec[:items] && param_spec[:items][:type]

    value.each_with_index do |item, index|
      validate_type "#{param_name}[#{index}]", item, param_spec[:items][:type]
      # Also validate range constraints for numeric items
      if item.is_a?(Numeric) && param_spec[:items].is_a?(Hash)
        validate_range "#{param_name}[#{index}]", item, param_spec[:items]
      end
    end
  end


  # Enum validation helper
  def validate_enum(param_name, value, enum_values)
    return if enum_values.include? value

    raise ArgumentError, "#{param_name} must be one of: #{enum_values.join ', '}"
  end


  # Generate complete INSTRUMENTA schema matching the static format
  # Recursively convert Ruby types to JSON Schema types in a parameter spec
  # Handles nested structures like items: { type: String }
  def convert_param_spec_to_json_schema(spec)
    return { type: spec.to_s.downcase } unless spec.is_a?(Hash)

    spec.each_with_object({}) do |(key, value), hash|
      hash[key] = case key
                  when :type
                    RUBY_TYPE_TO_JSON_TYPE[value] || value.to_s.downcase
                  when :items
                    # Recursively convert items schema
                    convert_param_spec_to_json_schema(value)
                  when :properties
                    # Recursively convert nested properties
                    value.transform_values { |v| convert_param_spec_to_json_schema(v) }
                  when :additionalProperties
                    # Recursively convert additionalProperties
                    convert_param_spec_to_json_schema(value)
                  else
                    # Copy other values as-is (enum, description, etc.)
                    value
                  end
    end
  end


  def instrumenta_schema
    schema = []

    @tools.each do |name, tool|
      tool_name = name.to_s
      description = name == :run_command ? PrimaMateria::dynamic_run_command_description : tool.description

      schema_entry = {
        type:     'function',
        function: {
          name:        tool_name,
          description:,
          parameters:  {
            type:       'object',
            properties: {},
            required:   []
          }
        }
      }

      # Build properties from tool params using recursive conversion
      properties = {}
      required   = []
      tool.params.each do |param_name, param_spec|
        properties[param_name.to_s] = convert_param_spec_to_json_schema(param_spec.to_h.except(:required, :normalize))
        required << param_name.to_s if param_spec.is_a?(Hash) && param_spec[:required]
      end

      schema_entry[:function][:parameters][:properties] = properties
      schema_entry[:function][:parameters][:required]   = required
      schema << schema_entry
    end

    # Add aliases as separate entries
    # tool_aliases.each do |alias_name, real_name|
    #   next unless @tools[real_name.to_sym]
    #
    #   schema << {
    #     type:     'function',
    #     function: {
    #       name:        alias_name,
    #       description: @tools[real_name.to_sym].description,
    #       parameters:  schema.find { |s| s[:function][:name] == real_name }[:function][:parameters]
    #     }
    #   }
    # end

    schema
  end


  def schema
    @tools.each_with_object({}) do |(name, tool), schema|
      tool_name = name.to_s

      # Extract required parameters
      required_params = tool.params.select do |_, spec|
        spec.is_a?(Hash) && spec[:required]
      end.keys.map(&:to_sym)

      # Extract forbidden parameters (none by default, can be extended)
      forbidden_params = []

      schema[tool_name] = {
        req:    required_params,
        forbid: forbidden_params
      }
    end
  end


  def tool_aliases
    {
      'readfile'          => 'read_file',
      'patchfile'         => 'patch_file',
      'createfile'        => 'create_file',
      'runcommand'        => 'run_command',
      'renamefile'        => 'rename_file',
      'telluser'          => 'tell_user',
      'oracleconjuration' => 'oracle_conjuration',
      'rejectstep'        => 'reject_step',
      'completestep'      => 'complete_step',
      'recallnotes'       => 'recall_notes',
      'recallhistory'     => 'recall_history',
      'fileoverview'      => 'file_overview',
      'removenote'        => 'remove_note',
      'aegis'             => 'aegis',
      'createtask'        => 'create_task',
      'executetask'       => 'execute_task',
      'updatetask'        => 'update_task',
      'evaluatetask'      => 'evaluate_task',
      'listtasks'         => 'list_tasks',
      'removetask'        => 'remove_task',
      'tmp_create_file'   => 'temp_create_file',
      'take_screenshot'   => 'captura_visus',
      'capturavisus'      => 'captura_visus',
      'screenshot'        => 'captura_visus'
    }
  end


  # Auto-memory for agent edits: after a successful write tool the
  # cartographer re-sights the touched path (corpus graph + delta fragment
  # glow). Best-effort and config-gated (cartography.observe_edits) -- a
  # failure here must never break the tool result.
  #
  # CRITICAL: the re-sight (Corpus.observe! -> sync!) walks the whole tree,
  # fingerprints every file, spawns a `git hash-object` per uncommitted file
  # and reindexes the changed ones inside one SQLite transaction. On a large
  # working set that is far too heavy to run synchronously on the flow thread:
  # it blocks the patch response and, under memory pressure from a bloated
  # WAL, could OOM the whole daemon (the "Ruby daemon exited" failure). So it
  # runs off-thread, serialized by a mutex so a burst of edits coalesces into
  # one re-sight at a time instead of piling concurrent transactions onto the
  # shared DB connection.
  OBSERVE_MUTEX = Mutex.new

  def observe_write(tool, args, out)
    return unless %w[create_file patch_file rename_file write_file].include?(tool)
    return if out.is_a?(Hash) && out[:error]
    return unless defined?(Mnemosyne) && Mnemosyne.respond_to?(:corpus_observe!)

    path = args[:path] || args[:to]
    return unless path && !path.to_s.empty?

    Thread.new do
      begin
        OBSERVE_MUTEX.synchronize { Mnemosyne.corpus_observe!(path) }
      rescue StandardError
        nil
      end
    end
  rescue StandardError
    nil
  end

  def handle(tool:, args: {}, context: nil, timeout: nil)
    tool = tool.to_s
    tool = tool_aliases[tool] || tool
    args = symbolize(args || {})

    # Leihfrist §7: each instrument holds a lease. run_command honours the
    # caller's explicit subprocess timeout; every other instrument is bounded by
    # its declared schema `timeout:`, else the æther's default patience. A silent
    # native hang must not starve the single serial worker FIFO.
    tool_timeout = resolve_lease(tool, args, timeout)

    # Log tool execution with truncated arguments to avoid bloat
    truncated_args = args.transform_values { |v| v.to_s.truncate 200 }
    puts "[PRIMA_MATERIA][HANDLE][#{tool.upcase.gsub '_', '_'}]: args: " \
         "#{truncated_args.inspect} (timeout: #{tool_timeout})"

    out = if @tools.key? tool.to_sym
            unless respond_to?(tool.to_sym)
              HorologiumAeternum.system_error("Unimplemented tool #{tool}", message: 'registered but no dispatch method exists')
              { error: "Tool #{tool} is registered but has no dispatch method", tool: tool }
            else
              HermeticExecutionDomain.execute timeout: tool_timeout do
                send(tool.to_sym, **args)
              end
            end
          else
            HorologiumAeternum.system_error("Unknown tool #{tool}")
            { error: "Unknown tool #{tool}" }
          end

    out = truncate_tool_output(tool, out)
    out = guard_output(tool, out)
    observe_write(tool, args, out)
    out
  rescue Oracle::StepTerminationException => e
    # Step completion is expected termination - handle differently based on context
    puts "[PRIMA_MATERIA][STEP_COMPLETE]: #{tool}: #{e.message.truncate(100)}"

    # For task step completion/rejection tools, return success instead of re-raising
    # This prevents "Hermetic execution failed" errors for expected step termination
    if tool.to_s.include?('task_') || tool.to_s.include?('complete_step') || tool.to_s.include?('reject_step')
      # puts { status: :success, message: e.message }.to_s
      raise e
    else
      # For Oracle context, let it propagate for proper handling
      raise e
    end
  rescue HermeticExecutionDomain::Error => e
    HorologiumAeternum.system_error("Hermetic execution failed for #{tool}", message: e.message.truncate(300))
    out = { error: "Hermetic execution failed for #{tool}: #{e.message.truncate(300)}" }
  rescue ArgumentError => e
    HorologiumAeternum.system_error("Bad args for #{tool}", message: "got: #{args.inspect.truncate 300}")
    out = { error: "Bad args for #{tool}: #{e.message}", got: args }
  rescue StandardError => e
    puts "[PRIMA_MATERIA][ERROR]: #{e.class}: #{e.message.truncate 200}"
    HorologiumAeternum.system_error("Unexpected failure in #{tool}", message: "#{e.class}: #{e.message}".truncate(300))
    out = { error: "#{tool} failed: #{e.class}: #{e.message}".truncate(500), tool: tool }
  ensure
    truncated_result = case out
                       when Hash then out.transform_values { |v| v.to_s.truncate 300 }
                       when String then out.truncate 300
                       else out.inspect
                       end
    puts "[PRIMA_MATERIA][HANDLE][#{tool.upcase.gsub '_', '_'}][RESULT]: " \
         "#{truncated_result.inspect}"
  end


  # Postcondition on every instrument result: a nil return is always a defect
  # (the model would otherwise receive `null` and report "no output"), and an
  # empty hash is flagged loudly so a silently-failing instrument cannot pass as
  # a clean no-op. This is the æther's first line of self-diagnosis.
  def guard_output(tool, out)
    if out.nil?
      HorologiumAeternum.system_error('Empty instrument output', message: "#{tool} returned nil")
      return { error: "#{tool} returned no output (nil)", tool: tool }
    end

    if out.respond_to?(:empty?) && out.empty?
      puts "[PRIMA_MATERIA][EMPTY] #{tool} returned an empty #{out.class} — possible silent failure"
    end

    out
  end


  # Self-diagnostic: scan the instrumentarium for structural defects that would
  # otherwise surface only as a silent runtime failure. Never raises — returns a
  # structured report for `veil --check` / the daemon to prove the core is sound
  # before the first instrument is dispatched.
  def audit
    problems = []

    @tools.each do |name, spec|
      problems << "#{name}: no dispatch method" unless respond_to?(name)
      problems << "#{name}: missing implementation" if spec.implementation.nil?
    end

    if defined?(CONFIG)
      %i[pid_file_path memory_db_path tm_ai_dir log_file_path api_key api_url
         model fast_model api_type port scaling project_root].each do |m|
        problems << "CONFIG.#{m} missing" unless CONFIG.respond_to?(m)
      end
    else
      problems << 'CONFIG not defined'
    end

    {
      tools: @tools.size,
      healthy: problems.empty?,
      problems: problems
    }
  end


  # Resolve the lease (Leihfrist) for an instrument. The æther lends each
  # instrument a bounded window so a silent native hang cannot starve the one
  # serial heart-chamber (the worker FIFO). run_command keeps its explicit
  # subprocess timeout; long conjurations may declare a longer lease.
  def resolve_lease(tool, args, fallback)
    declared = @tools.key?(tool.to_sym) ? @tools[tool.to_sym].timeout : nil
    explicit = args[:timeout]

    if tool.to_s == 'run_command'
      # run_command's true bound is its subprocess timeout (param default 30s),
      # not the schema `timeout:` field. The æther's patience is only a net.
      explicit || fallback || DEFAULT_LEASE
    else
      declared || explicit || fallback || DEFAULT_LEASE
    end
  end


  def symbolize(obj)
    case obj
    when Hash  then obj.each_with_object({}) { |(k, v), h| h[k.to_sym] = symbolize v }
    when Array then obj.map { |v| symbolize v }
    else obj
    end
  end


  # Truncate tool output to a per-tool character limit with a structural audit
  # notice. Prevents context-window flooding from large reads / commands. The
  # limit resolves scaling-config first, then the static table, then the global
  # default. Truncation is *structural*, never a full copy: long string values
  # are capped, nested arrays/hashes collapse to a placeholder, and a single
  # lean notice replaces the old `_original_chars`/`_limit`/`partial` envelope
  # that paid twice for the same Leviathan.
  def truncate_tool_output(tool, out)
    return out if out.nil? || out.is_a?(Oracle::StepTerminationException)

    limit = configured_tool_limit(tool)
    original = nil

    truncated = case out
                when String
                  return out if out.length <= limit
                  original = out.length
                  "#{out[0, limit]}…\n\n[TRUNCATED: #{original} → #{limit} chars. Use range/limit params to narrow results.]"
                when Hash
                  json = out.to_json
                  return out if json.length <= limit
                  original = json.length
                  cap = [limit / 2, 1].max
                  out.each_with_object({}) do |(k, v), h|
                    h[k] = case v
                           when String then v[0, cap]
                           when Array  then "[#{v.length} items omitted]"
                           when Hash   then "{#{v.size} keys omitted}"
                           else v
                           end
                  end.merge(_truncated: true,
                            _notice: "[TRUNCATED: #{original} → #{limit} chars. Use range/limit params to narrow results.]")
                when Array
                  json = out.to_json
                  return out if json.length <= limit
                  original = json.length
                  { _truncated: true,
                    _notice: "[TRUNCATED: #{original} → #{limit} chars. #{out.length} items. Use range/limit params to narrow results.]",
                    partial: out.first([out.length, 8].min) }
                else
                  out
                end

    truncated
  end

  # Slim per-tool output limit: the `.aethercodex` `scaling:` section wins, then
  # the static table, then the global default. `file_overview`/`run_command`/
  # `recall_notes` map onto their scaling buckets; everything else falls through
  # untouched.
  def configured_tool_limit(tool)
    key = { file_overview: :file_overview, run_command: :run_command,
            recall_notes: :recall_notes, recall_fragments: :recall_notes }.fetch(tool.to_sym, nil)
    sc = defined?(CONFIG) && CONFIG.respond_to?(:scaling) ? CONFIG.scaling : {}
    from_scaling = sc.dig(key, :max_chars) if key
    from_scaling || TOOL_OUTPUT_LIMITS[tool.to_sym] || DEFAULT_MAX_OUTPUT_CHARS
  end


  # Get merged allowed commands (default + custom)
  def self.allowed_commands
    default_commands = ALLOW_CMDS
    custom_commands = CONFIG::allowed_commands
    # If custom commands include wildcard, allow everything
    # Belt: check for // (from CONFIG)  Suspenders: check for * in pattern source
    return [//] if custom_commands.any? { |re| // == re }
    return [//] if custom_commands.any? { |re| re.source.include?('*') }
    
    default_commands + custom_commands
  end
  

  def self.blocked_commands
    CONFIG::blocked_commands
  end

  # Dynamic description for run_command tool — reflects live config
  def self.dynamic_run_command_description
    allowed = allowed_commands
    if allowed.any? { |re| // == re }
      "Conjure the shell: summon a command in the project's base dir.\n\n\n" \
      "ALL commands are permitted (wildcard: *)."
    else
      cmds = (ALLOW_CMDS + allowed).map { |re| re.source.sub(/\A\^/, '').sub(/\\b\z/, '') }.reject(&:empty?).uniq
      "Conjure the shell: summon a command in the project's base dir.\n\n\n" \
      "Permitted: #{cmds.join(', ')}."
    end
  end

  ALLOW_CMDS   = [/^rspec\b/, /^rubocop\b/, /^git\b/, /^ls\b/, /^cat\b/, /^mkdir\b/,
                  /^\$TM_QUERY\b/, /^echo\b/, /^grep\b/, /^bundle exec ruby\b/,
                  /^bundle exec irb\b/, /^bundle exec rspec\b/, /^ruby\b/, /^irb\b/, /^cd\b/, 
                  /^curl\b/, /^ag\b/, /^find\b/, /^tail\b/, /^ast-grep\b/, /^which\b/, /^wc\b/,
                  /^oc\b/, /^file\b/, /^hexdump\b/, %r{^/usr/sbin/screencapture\b}].freeze
  DENY_PATHS   = [/\.aethercodex$/, /\.env$/, %r{\.git/}].freeze
  MAX_DIFF     = 800
  MAX_CMD_TIME = 10
  DEFAULT_LEASE = 60 # seconds — the æther's default patience for any instrument

  # Per-tool output character limits — prevents context-window flooding.
  # Tools not listed here fall back to DEFAULT_MAX_OUTPUT_CHARS.
  TOOL_OUTPUT_LIMITS = {
    file_overview:        4000,
    read_file:            8000,
    run_command:          6000,
    recall_notes:         4000,
    recall_history:       4000,
    metempsychosis:       4000,
    symbolic_patch_file:  5000,
    oracle_conjuration:   6000,
    evaluate_task:        5000,
    list_tasks:           3000,
  }.freeze
  DEFAULT_MAX_OUTPUT_CHARS = 12_000
end