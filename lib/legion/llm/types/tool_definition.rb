# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/llm/canonical/tool_definition'

module Legion
  module LLM
    module Types
      TOOL_NAME_MAX_LENGTH = 64
      ToolDefinition = ::Data.define(:name, :description, :parameters, :source) do
        def self.build(name:, description: '', parameters: nil, source: nil)
          new(
            sanitize_tool_name(name),
            description.to_s,
            Legion::Extensions::Llm::Canonical::ToolDefinition.normalize_parameters(parameters),
            source || { type: :builtin }
          )
        end

        def self.from_hash(hash, source: nil)
          normalized = hash.respond_to?(:transform_keys) ? hash.transform_keys(&:to_sym) : {}
          build(
            name:        normalized[:name],
            description: normalized[:description],
            parameters:  normalized[:parameters] || normalized[:input_schema],
            source:      source || normalized[:source]
          )
        end

        def self.from_tool_class(tool_class, source: nil)
          raw_name = tool_class.respond_to?(:tool_name) ? tool_class.tool_name : tool_class.name.to_s
          build(
            name:        raw_name,
            description: tool_class.respond_to?(:description) ? tool_class.description : '',
            parameters:  tool_class.respond_to?(:input_schema) ? tool_class.input_schema : {},
            source:      source || { type: :registry, tool_class: tool_class }
          )
        end

        def self.from_registry_entry(entry)
          source = {
            type:       entry[:tool_class] ? :registry : :extension,
            tool_class: entry[:tool_class],
            extension:  entry[:extension],
            runner:     entry[:runner],
            function:   entry[:function]
          }.compact
          if entry[:dispatch_type] == :mcp_remote
            server = entry[:mcp_server] || entry[:extension].to_s.delete_prefix('mcp:')
            source.merge!(type: :mcp, server: server, registry_name: entry[:name])
          end

          build(
            name:        entry[:name],
            description: entry[:description],
            parameters:  entry[:input_schema] || entry[:parameters],
            source:      source.compact
          )
        end

        def self.sanitize_tool_name(raw)
          name = raw.to_s.tr('.', '_')
          name = name.gsub(/[^a-zA-Z0-9_-]/, '')
          if name.length > TOOL_NAME_MAX_LENGTH
            # Registry names often share the entire prefix. Keep a stable
            # suffix for the function, independent of catalogue order.
            suffix = Digest::SHA256.hexdigest(raw.to_s)[0, 16]
            name = "#{name[0, TOOL_NAME_MAX_LENGTH - suffix.length - 1]}_#{suffix}"
          end
          name.empty? ? 'tool' : name
        end

        def to_h
          {
            name:        name,
            description: description,
            parameters:  parameters
          }.compact
        end
      end
    end
  end
end
