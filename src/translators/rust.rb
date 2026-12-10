require_relative 'abstract_translator'
require_relative 'translator_helper'

module Translators
  #
  # SplashKit Rust Library code generator
  #
  class Rust < AbstractTranslator
    include TranslatorHelper

    def initialize(data, logging = false)
      super(data, logging)
    end

    #
    # Generate the splashkit crate
    #
    def render_templates
      {
        'splashkit/src/lib.rs' => read_template('lib.rs'),
        'splashkit/build.rs' => read_template('build.rs'),
        'splashkit/Cargo.toml' => read_template('Cargo.toml')
      }
    end

    #=== internal ===

    RUST_IDENTIFIER_CASES = {
      types:      :pascal_case,
      functions:  :snake_case,
      variables:  :snake_case,
      fields:     :snake_case,
      constants:  :upper_case
    }

    RUST_KEYWORDS = %w[
      as break const continue crate else enum extern false fn for if impl in
      let loop match mod move mut pub ref return self Self static struct super
      trait true type unsafe use where while async await dyn gen
    ].freeze

    #
    # Direct type map primitive data types between the adapter and library code.
    #
    DIRECT_TYPES = {
      'int8_t'          => 'i8',
      'int'             => 'i32',
      'short'           => 'i16',
      'int64_t'         => 'i64',
      'float'           => 'f32',
      'double'          => 'f64',
      'byte'            => 'u8',
      'unsigned int'    => 'u32',
      'unsigned short'  => 'u16'
    }

    SK_TYPES_TO_LIB_TYPES = {
      'bool'      => 'i32',
      'enum'      => 'i32',
      'char'      => 'u8',
      'unsigned char'   => 'u8',
    }

    SK_TYPES_TO_RUST_TYPES = {
      'bool'      => 'bool',
      'char'      => 'char',
      'unsigned char'   => 'char',
      'string' => 'String'
    }

    #
    # Generate a Rust type signature from a SK function
    #
    def signature_syntax(function, function_name, parameter_list, return_type, opts = {})
      func_suffix = " -> #{return_type}" if is_func?(function)
      "fn #{function_name}(#{parameter_list})#{func_suffix}"
    end

    def sk_function_name_for(function)
      "#{function[:name].function_case}#{function[:attributes][:suffix].nil? ? '':'_'}#{function[:attributes][:suffix]}"
    end

    def rust_vector_element_type_supported?(type)
      direct_types_hash.key?(type) ||
        language_types_hash.key?(type) ||
        @enums.any? { |enum| enum[:name] == type } ||
        @structs.any? { |struct| struct[:name] == type } ||
        @typealiases.any? { |typealias| typealias[:name] == type }
    end

    def rust_variable_name(name)
      variable_name = name.to_s.variable_case
      return "sk_#{variable_name}" if %w[crate self Self super].include?(variable_name)
      RUST_KEYWORDS.include?(variable_name) ? "r##{variable_name}" : variable_name
    end

    def rust_function_modules
      function_groups = {}
      @data.each do |header_name, header_data|
        next unless header_data.is_a?(Hash) && header_data[:functions].is_a?(Array)

        group = (header_data[:group] || header_name).to_s.variable_case
        header_data[:functions].each do |function|
          function_groups[function.object_id] = group
        end
      end

      modules = @functions.group_by { |function| function[:name].to_s.variable_case }
      modules.map do |name, functions|
        identifier = rust_variable_name(name)
        groups = functions.filter_map { |function| function_groups[function.object_id] }.uniq.sort
        {
          identifier: identifier,
          file_name: identifier.delete_prefix('r#'),
          functions: functions.sort_by { |function| sk_function_name_for(function) },
          group: groups.first || 'other'
        }
      end.sort_by { |function_module| [function_module[:group], function_module[:identifier]] }
    end

    def rust_struct_field_type(type_data)
      type = lib_type_for(type_data, ignore_array: true)
      if void_pointer?(type_data)
        type = '*mut c_void'
      elsif type_data[:is_pointer]
        type = "*mut #{type}"
      end
      type = "[#{type}; #{array_size_as_one_dimensional(type_data)}]" if type_data[:is_array]
      type
    end

    def rust_function_pointer_type(function_pointer)
      parameters = function_pointer[:parameters].values
                                                   .map { |parameter| lib_type_for(parameter) }
                                                   .join(', ')
      return_type = function_pointer[:return]
      suffix = " -> #{lib_type_for(return_type)}" if return_type[:type] != 'void'
      "Option<unsafe extern \"C\" fn(#{parameters})#{suffix}>"
    end

    #
    # Convert a list of parameters to a Rust parameter list
    # Use the type conversion function to get which type to use
    # as this function is used to for both Library and Front-End code
    #
    def parameter_list_syntax(parameters, type_conversion_fn, opts = {})
      parameters.map do |param_name, param_data|
        type = send(type_conversion_fn, param_data)
        if !opts[:is_lib] && param_data[:type] == 'string'
          type = if param_data[:is_reference]
            param_data[:is_const] ? '&str' : '&mut String'
          else
            '&str'
          end
          "#{rust_variable_name(param_name)}: #{type}"
        else
          is_lib_reference = opts[:is_lib] && param_data[:is_reference] &&
                             !param_data[:is_const]
          var = if param_data[:is_reference] && (!opts[:is_lib] || is_lib_reference)
            param_data[:is_const] && !opts[:is_lib] ? '&' : '&mut '
          else
            ''
          end
          "#{rust_variable_name(param_name)}: #{var}#{type}"
        end
      end.join(', ')
    end

    #
    # Joins the argument list using a comma
    #
    def argument_list_syntax(arguments)
      arguments.map do |arg_data|
        param_data = arg_data[:param_data]
        if param_data[:is_reference] && !param_data[:is_const]
          "&mut #{arg_data[:name]}"
        else
          arg_data[:name]
        end
      end.join(', ')
    end

    #
    # Handle any explicitly mapped data types
    #
    def type_exceptions(type_data, type_conversion_fn, opts = {})
      if function_pointer?(type_data)
        function_pointer = @function_pointers.find { |item| item[:name] == type_data[:type] }
        return rust_function_pointer_type(function_pointer) if opts[:is_lib]
        return function_pointer[:name].type_case
      end

      if void_pointer?(type_data)
        return '__sklib_ptr' if opts[:is_lib]
        return '*mut c_void'
      end

      if type_data[:is_pointer]
        element_type = type_data.merge(is_pointer: false)
        return "*mut #{lib_type_for(element_type)}" if opts[:is_lib]
        return "*mut #{sk_type_for(element_type)}"
      end

      return nil unless vector_type?(type_data)

      vector_type = type_data[:type_parameter]
      unless rust_vector_element_type_supported?(vector_type)
        raise "Rust vectors with element type `#{vector_type}` are not yet supported"
      end

      return "__sklib_vector_#{vector_type}" if opts[:is_lib]

      "Vec<#{sk_type_for(vector_type)}>"
    end

  end
end
