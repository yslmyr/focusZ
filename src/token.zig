//! Syntax token model (architecture review 2026-09-26, A5): a bottom-layer
//! pure enum+struct with no project imports, so the renderer can classify
//! colors WITHOUT importing the tokenizer (the old render.zig ->
//! highlight.zig edge pierced render's "theme/c/platform only" layer
//! boundary). Token kinds mirror focus's Token_Type (src/langs/common.jai)
//! so a .focus-theme key maps 1:1: code_keyword -> .keyword, ...
//! highlight.zig re-exports both for the tokenizer's users.

pub const TokenKind = enum {
    normal, // code_default: whitespace / characters with no better class
    identifier, // code_identifier
    keyword, // code_keyword
    type, // code_type
    value, // code_value: null/true/false, ALL_CAPS constants
    modifier, // code_modifier
    attribute, // code_attribute: @builtin / #directive
    function, // code_function: word immediately followed by '('
    punctuation, // code_punctuation
    operation, // code_operation
    string, // code_string_literal
    char_literal, // code_char_literal
    number, // code_number
    comment, // code_comment
    multiline_comment, // code_multiline_comment
};

pub const Token = struct {
    start: usize, // byte offset in the line
    len: usize, // byte length
    kind: TokenKind,
};
