(comment) @comment

;; ── Specific selector atoms (parent-context so they win dedup over the
;;    generic @tag element selector) ──
(pseudo_element_selector (tag_name) @css-pseudo-element)
(pseudo_class_selector (class_name) @css-pseudo-class)
(class_selector (class_name) @css-class)
(id_name) @css-id
(attribute_name) @css-attribute
(namespace_name) @css-namespace

;; ── Element / universal / nesting selectors ──
(tag_name) @tag
(nesting_selector) @tag
(universal_selector) @tag

;; ── Declarations ──
((property_name) @css-custom-property (#match? @css-custom-property "^--"))
(property_name) @css-property
(feature_name) @css-property-media

;; ── Values ──
(color_value) @css-color
(function_name) @css-function
(unit) @css-unit
((plain_value) @variable (#match? @variable "^--"))
(attribute_selector (plain_value) @string)

(string_value) @string
(integer_value) @number
(float_value) @number

;; ── At-rules & keywords ──
(important) @keyword
(at_keyword) @keyword
(to) @keyword
(from) @keyword

;; ── Operators ──
"~" @operator
">" @operator
"+" @operator
"-" @operator
"*" @operator
"/" @operator
"=" @operator
"^=" @operator
"|=" @operator
"~=" @operator
"$=" @operator
"*=" @operator

"and" @operator
"or" @operator
"not" @operator
"only" @operator

;; ── Punctuation ──
[
  "#"
  ","
  "."
  ":"
  "::"
  ";"
] @punctuation.delimiter

[
  "{"
  ")"
  "("
  "}"
] @punctuation.bracket
