# frozen_string_literal: true

require_relative 'link'

module AetherOracle
  # Link-tier commands stay pure stdlib. Veil uses a lightweight setup path;
  # other brain commands load the full CLI only when requested.
  module CLI
    BRAIN_COMMANDS = %w[ask chamber dialog talk server config context task logs repl veil hydra
                        atlas --atlas map
                        forge git-forge gitforge
                        read cat inspect ov write new mv rename files ast grep notes mem
                        note history hist search find aegis sessions seal seals git-forge forge
                        agenda intent].freeze

    VERSION_FLAGS = %w[version -v --version].freeze

    def self.run(argv)
      command = argv.first

      # Pure-stdlib: report the gem version without loading the brain tier.
      return print_version if VERSION_FLAGS.include?(command)

      # Hermetic default: bare `aetheroracle` enters the Dialog-Kammer, not a
      # dry usage line. Link-tier commands (peers / heartbeat / invoke) stay
      # pure-stdlib and are dispatched below without loading the brain.
      if command.nil? || BRAIN_COMMANDS.include?(command)
        status = run_brain(argv)
        return status.is_a?(Integer) ? status : 0
      end

      Link.run(argv.dup)
      0
    end

    def self.print_version
      require_relative 'version'
      puts "ÆtherCodex v#{VERSION}"
      0
    end

    def self.run_brain(argv)
      # htmldiff is vendored because its source is not represented by the gemspec.
      # It must precede the veil branch: `veil --check` probes the full
      # instrumentarium, which requires Scriptorium → htmldiff.
      vendor = File.expand_path('../../ruby/vendored/htmldiff', __dir__)
      $LOAD_PATH.unshift(vendor) unless $LOAD_PATH.include?(vendor)

      if argv.first == 'veil'
        require_relative '../../ruby/config'
        require_relative '../../ruby/aether_veil'
        return AetherVeil.run(argv.drop(1))
      end

      require_relative '../../ruby/cli'
      ARGV.replace(argv.dup)
      ÆtherCodexCLI.new.run
    rescue LoadError => e
      warn "brain unavailable: #{e.message}"
      warn 'install the brain gems first: gem install aetheroracle'
      exit 1
    end
  end
end