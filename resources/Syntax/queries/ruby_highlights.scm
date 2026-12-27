; Ruby highlights — specific patterns FIRST, generic fallback LAST.
; The tokenizer keeps the *first* capture emitted for a given range
; (tree-sitter orders overlapping captures by pattern index), so the
; blanket `(identifier)` fallback must come last to avoid shadowing
; method names, call sites, parameters and block locals.

; ── Class / module declaration names → entity.name.type.{class,module} ──
(class name: (constant) @type.definition.class)
(module name: (constant) @type.definition.module)

; ── Method definitions → entity.name.function ──
(method name: [(identifier) (constant)] @function.method)
(singleton_method name: [(identifier) (constant)] @function.method)
(alias (identifier) @function.method)
(setter (identifier) @function.method)

; ── Keywords ──
[
  "alias"
  "and"
  "begin"
  "break"
  "case"
  "class"
  "def"
  "do"
  "else"
  "elsif"
  "end"
  "ensure"
  "for"
  "if"
  "in"
  "module"
  "next"
  "or"
  "rescue"
  "retry"
  "return"
  "then"
  "unless"
  "until"
  "when"
  "while"
  "yield"
] @keyword

((identifier) @keyword
 (#match? @keyword "^(private|protected|public)$"))

; ── Function calls → variable.other.function ──
"defined?" @function.builtin

(call
  method: [(identifier) (constant)] @function.call)

((identifier) @function.builtin
 (#eq? @function.builtin "require"))

; ── Constants ──
; ALL-CAPS references/assignments → constant.other
((constant) @constant.other
 (#match? @constant.other "^[A-Z][A-Z0-9_]*$"))

; CamelCase class references → support.class
((constant) @support.class
 (#match? @support.class "^[A-Z]"))

; ── Instance / class variables → variable.other.readwrite.instance ──
[
  (instance_variable)
  (class_variable)
] @variable.other.readwrite.instance

; ── Builtin constants (__FILE__ etc.) ──
((identifier) @constant.builtin
 (#match? @constant.builtin "^__(FILE|LINE|ENCODING)__$"))

(file) @constant.builtin
(line) @constant.builtin
(encoding) @constant.builtin

(hash_splat_nil
  "**" @operator) @constant.builtin

; ── self / super → variable.language ──
[
  (self)
  (super)
] @variable.builtin

; ── Method parameters → variable.parameter ──
(method_parameters (identifier) @variable.parameter)
(destructured_parameter (identifier) @variable.parameter)
(hash_splat_parameter (identifier) @variable.parameter)
(lambda_parameters (identifier) @variable.parameter)
(splat_parameter (identifier) @variable.parameter)

(keyword_parameter name: (identifier) @variable.parameter)
(optional_parameter name: (identifier) @variable.parameter)

; ── Block parameters → variable.other.block ──
(block_parameter (identifier) @variable.other.block)
(block_parameters (identifier) @variable.other.block)

; ── Literals ──
[
  (string)
  (bare_string)
  (subshell)
  (heredoc_body)
  (heredoc_beginning)
] @string

; Symbols → constant.other.symbol
[
  (simple_symbol)
  (delimited_symbol)
  (hash_key_symbol)
  (bare_symbol)
] @constant.other.symbol

(regex) @string.special.regex
(escape_sequence) @escape

[
  (integer)
  (float)
] @number

[
  (nil)
  (true)
  (false)
] @constant.builtin

(interpolation
  "#{" @punctuation.special
  "}" @punctuation.special) @embedded

(comment) @comment

; ── Operators ──
[
  "="
  "=>"
  "->"
] @operator

[
  ","
  ";"
  "."
] @punctuation.delimiter

[
  "("
  ")"
  "["
  "]"
  "{"
  "}"
  "%w("
  "%i("
] @punctuation.bracket

; ── Fallback identifier → variable.other (LAST, so specific patterns win) ──
(identifier) @variable.other
