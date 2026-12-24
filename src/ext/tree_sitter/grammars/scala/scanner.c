#include "tree_sitter/alloc.h"
#include "tree_sitter/array.h"
#include "tree_sitter/parser.h"

#include <string.h>

// #define DEBUG

#ifdef DEBUG
#define LOG(...) fprintf(stderr, __VA_ARGS__)
#else
#define LOG(...)
#endif

// Order must mirror the externals array in grammar.js exactly: tree-sitter
// couples the two by index.
enum TokenType {
  AUTOMATIC_SEMICOLON,
  INDENT,
  OUTDENT,
  COMMA_OUTDENT,
  SIMPLE_STRING_START,
  SIMPLE_STRING_MIDDLE,
  SIMPLE_MULTILINE_STRING_START,
  INTERPOLATED_STRING_MIDDLE,
  INTERPOLATED_MULTILINE_STRING_MIDDLE,
  RAW_STRING_START,
  RAW_STRING_MIDDLE,
  RAW_STRING_MULTILINE_MIDDLE,
  SINGLE_LINE_STRING_END,
  MULTILINE_STRING_END,
  ELSE,
  CATCH,
  FINALLY,
  EXTENDS,
  DERIVES,
  WITH,
  BLOCK_COMMENT,
  SUPPRESS_BLOCK_COMMENT,
  ERROR_SENTINEL,
  COLON_EOL,
  POSTFIX_OP,
  POSTFIX_STAR,
  FLOATING_POINT_WITH_SEPARATORS,
  END_KEYWORD,
  // Zero-width, emitted right before a control-tail keyword (catch, finally,
  // else, then, or yield) where the grammar allows one, so construct bodies
  // share one follow column instead of per-keyword ones.
  CONTROL_TAIL_GATE,
  XML_TAG_START,
  ERASED_MODIFIER,
  OPEN_MODIFIER,
  OPAQUE_MODIFIER,
  INFIX_MODIFIER,
  TRACKED_MODIFIER,
  TRANSPARENT_MODIFIER,
  INLINE_MODIFIER,
  INTO_MODIFIER,
  UPDATE_MODIFIER,
  CONSUME_MODIFIER,
  USES,
  OP_LEFT_OR,
  OP_LEFT_XOR,
  OP_LEFT_AND,
  OP_LEFT_EQ,
  OP_LEFT_REL,
  OP_LEFT_COLON,
  OP_LEFT_ADD,
  OP_LEFT_MUL,
  OP_LEFT_OTHER,
  OP_NAME,
  USING_DIRECTIVE_START,
  CASE_DEFINITION_KEYWORD,
  DEF_SEMICOLON,
  WILDCARD_BOUND_START,
  WORD_OPERATOR_EOL,
  NAME_GATE,
  CASE_BODY_INDENT
};

// Mirrors enum TokenType above.
const char* token_name[] = {
  "AUTOMATIC_SEMICOLON",
  "INDENT",
  "OUTDENT",
  "COMMA_OUTDENT",
  "SIMPLE_STRING_START",
  "SIMPLE_STRING_MIDDLE",
  "SIMPLE_MULTILINE_STRING_START",
  "INTERPOLATED_STRING_MIDDLE",
  "INTERPOLATED_MULTILINE_STRING_MIDDLE",
  "RAW_STRING_START",
  "RAW_STRING_MIDDLE",
  "RAW_STRING_MULTILINE_MIDDLE",
  "SINGLE_LINE_STRING_END",
  "MULTILINE_STRING_END",
  "ELSE",
  "CATCH",
  "FINALLY",
  "EXTENDS",
  "DERIVES",
  "WITH",
  "BLOCK_COMMENT",
  "SUPPRESS_BLOCK_COMMENT",
  "ERROR_SENTINEL",
  "COLON_EOL",
  "POSTFIX_OP",
  "POSTFIX_STAR",
  "FLOATING_POINT_WITH_SEPARATORS",
  "END_KEYWORD",
  "CONTROL_TAIL_GATE",
  "XML_TAG_START",
  "ERASED_MODIFIER",
  "OPEN_MODIFIER",
  "OPAQUE_MODIFIER",
  "INFIX_MODIFIER",
  "TRACKED_MODIFIER",
  "TRANSPARENT_MODIFIER",
  "INLINE_MODIFIER",
  "INTO_MODIFIER",
  "UPDATE_MODIFIER",
  "CONSUME_MODIFIER",
  "USES",
  "OP_LEFT_OR",
  "OP_LEFT_XOR",
  "OP_LEFT_AND",
  "OP_LEFT_EQ",
  "OP_LEFT_REL",
  "OP_LEFT_COLON",
  "OP_LEFT_ADD",
  "OP_LEFT_MUL",
  "OP_LEFT_OTHER",
  "OP_NAME",
  "USING_DIRECTIVE_START",
  "CASE_DEFINITION_KEYWORD",
  "DEF_SEMICOLON",
  "WILDCARD_BOUND_START",
  "WORD_OPERATOR_EOL",
  "NAME_GATE",
  "CASE_BODY_INDENT"
};

typedef struct {
  Array(int16_t) indents;
  int16_t last_indentation_size;
  int16_t last_newline_count;
  int16_t last_column;
  // The lookahead at the position last_column names. Two lines can share a
  // column, so the character keeps the saved newline from being recovered at
  // an unrelated position further down.
  int16_t last_char;
  int16_t after_colon_eol;
  // The indentation of the line the current statement starts on, as of the
  // last line break that ended a statement or opened a region. -1 when
  // unknown.
  int16_t statement_indent;
  // The column where the body of a same-line colon lambda starts, -1 when
  // none is pending. CASE_INDENT_FLAG is added when the body is a case clause.
  // AFTER_CONTROL_TAIL when the last token was a control tail gate.
  int16_t lambda_column;
} Scanner;

void *tree_sitter_scala_external_scanner_create() {
  Scanner *scanner = ts_calloc(1, sizeof(Scanner));
  array_init(&scanner->indents);
  scanner->last_indentation_size = -1;
  scanner->last_column = -1;
  scanner->statement_indent = -1;
  scanner->lambda_column = -1;
  return scanner;
}

void tree_sitter_scala_external_scanner_destroy(void *payload) {
  Scanner *scanner = payload;
  array_delete(&scanner->indents);
  ts_free(scanner);
}

unsigned tree_sitter_scala_external_scanner_serialize(void *payload, char *buffer) {
  Scanner *scanner = (Scanner*)payload;

  if ((scanner->indents.size + 7) * sizeof(int16_t) > TREE_SITTER_SERIALIZATION_BUFFER_SIZE) {
    return 0;
  }

  size_t size = 0;
  memcpy(buffer + size, &scanner->last_indentation_size, sizeof(int16_t));
  size += sizeof(int16_t);
  memcpy(buffer + size, &scanner->last_newline_count, sizeof(int16_t));
  size += sizeof(int16_t);
  memcpy(buffer + size, &scanner->last_column, sizeof(int16_t));
  size += sizeof(int16_t);
  memcpy(buffer + size, &scanner->last_char, sizeof(int16_t));
  size += sizeof(int16_t);
  memcpy(buffer + size, &scanner->after_colon_eol, sizeof(int16_t));
  size += sizeof(int16_t);
  memcpy(buffer + size, &scanner->statement_indent, sizeof(int16_t));
  size += sizeof(int16_t);
  memcpy(buffer + size, &scanner->lambda_column, sizeof(int16_t));
  size += sizeof(int16_t);

  for (unsigned i = 0; i < scanner->indents.size; i++) {
    memcpy(buffer + size, &scanner->indents.contents[i], sizeof(int16_t));
    size += sizeof(int16_t);
  }

  return size;
}

void tree_sitter_scala_external_scanner_deserialize(void *payload, const char *buffer,
                                                    unsigned length) {
  Scanner *scanner = (Scanner*)payload;
  array_clear(&scanner->indents);
  scanner->last_indentation_size = -1;
  scanner->last_column = -1;
  scanner->last_char = 0;
  scanner->last_newline_count = 0;
  scanner->after_colon_eol = 0;
  scanner->statement_indent = -1;
  scanner->lambda_column = -1;

  if (length == 0) {
    return;
  }

  size_t size = 0;

  scanner->last_indentation_size = *(int16_t *)&buffer[size];
  size += sizeof(int16_t);
  scanner->last_newline_count = *(int16_t *)&buffer[size];
  size += sizeof(int16_t);
  scanner->last_column = *(int16_t *)&buffer[size];
  size += sizeof(int16_t);
  scanner->last_char = *(int16_t *)&buffer[size];
  size += sizeof(int16_t);
  scanner->after_colon_eol = *(int16_t *)&buffer[size];
  size += sizeof(int16_t);
  scanner->statement_indent = *(int16_t *)&buffer[size];
  size += sizeof(int16_t);
  scanner->lambda_column = *(int16_t *)&buffer[size];
  size += sizeof(int16_t);

  unsigned count = (length - (unsigned)size) / sizeof(int16_t);
  if (count > 0) {
    array_reserve(&scanner->indents, count);
    memcpy(scanner->indents.contents, &buffer[size], count * sizeof(int16_t));
    scanner->indents.size = count;
  }
}

// The C locale sets of iswspace, iswalpha and iswalnum, spelled out. No locale
// is ever installed here, and the library calls showed up in the parse profile.
static inline bool is_space(int32_t c) {
  return c == ' ' || (c >= '\t' && c <= '\r');
}

static inline bool is_alpha(int32_t c) {
  return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
}

static inline bool is_alnum(int32_t c) {
  return is_alpha(c) || (c >= '0' && c <= '9');
}

static inline bool is_word_start(int32_t c) {
  return is_alpha(c) || c == '_' || c == '$';
}

static inline void advance(TSLexer *lexer) { lexer->advance(lexer, false); }

static inline void skip(TSLexer *lexer) { lexer->advance(lexer, true); }

static bool advance_past_blanks(TSLexer *lexer) {
  bool found = false;
  while (lexer->lookahead == ' ' || lexer->lookahead == '\t') {
    advance(lexer);
    found = true;
  }
  return found;
}

// Marks an indent region whose `case` clauses align with their `match`/`catch`
// (Scala 3 same-width case). Such a region also closes on a same-width line
// that is not another `case` clause. The flag is packed into the int16 width.
#define CASE_INDENT_FLAG ((int16_t)0x4000)

// Marks the region of a `case` clause's body (CASE_BODY_INDENT). Like a case
// region, it keeps a leading infix operator only when the operator is deeper
// than the enclosing region, so `|| b` after a `case` body at the width of the
// `match` line continues the `match`.
#define CASE_BODY_FLAG ((int16_t)0x2000)

// Marks the region of a lambda body that starts on the line of its colon.
// scalac ends it at the line end (its SingleLineLambda region and ENDlambda).
#define LAMBDA_LINE_FLAG ((int16_t)0x1000)

#define AFTER_CONTROL_TAIL ((int16_t)-2)

static inline int16_t indent_width(int16_t entry) {
  return entry == -1 ? -1 : (int16_t)(entry & 0x0FFF);
}

// From anywhere on a line, the column of the next line that isn't blank, or
// -1 at the end of the input. Advances the lexer, so call it after mark_end.
static int16_t next_line_column(TSLexer *lexer) {
  while (!lexer->eof(lexer) && lexer->lookahead != '\n') {
    advance(lexer);
  }
  while (!lexer->eof(lexer)) {
    advance(lexer);  // the '\n'
    advance_past_blanks(lexer);
    if (lexer->lookahead == '\r') {
      advance(lexer);
    }
    if (lexer->lookahead != '\n' && !lexer->eof(lexer)) {
      return (int16_t)lexer->get_column(lexer);
    }
  }
  return -1;
}

// Does a line at `width` sit exactly at the width of a flagged same-width
// case region `prev`? Shared by every close site of such regions.
static inline bool at_case_region_width(int16_t prev, int16_t width) {
  return prev != -1 && (prev & CASE_INDENT_FLAG) && width == indent_width(prev);
}

// ASCII opchars, deliberately without `/`, which could open a comment. An
// operator starting with `/` or a Unicode opchar never takes the external
// layout paths gated on this; the internal operator tokens handle it.
// See: https://www.scala-lang.org/api/3.x/docs/changed-features/operators.html
static bool is_op_char(int32_t c) {
  switch (c) {
    case '!': case '#': case '%': case '&':
    case '*': case '+': case '-': case '<':
    case '=': case '>': case '?': case '@':
    case '\\': case '^': case '|': case '~':
    case ':':
      return true;
    default:
      return false;
  }
}

// SLS 6.12.3 gives an operator its precedence by its first character. An
// operator ending in `/` is never right-associative and never an assignment,
// so the left-associative class is the whole answer. The partition matches
// OP_TOKEN in grammar.js, whose first-character sets it has to agree with.
// `/` is absent because is_op_char rejects it, so no caller can pass one.
static enum TokenType op_left_class(int32_t first) {
  switch (first) {
    case '|': return OP_LEFT_OR;
    case '^': return OP_LEFT_XOR;
    case '&': return OP_LEFT_AND;
    case '=': case '!': return OP_LEFT_EQ;
    case '<': case '>': return OP_LEFT_REL;
    case ':': return OP_LEFT_COLON;
    case '+': case '-': return OP_LEFT_ADD;
    case '*': case '%': return OP_LEFT_MUL;
    default: return OP_LEFT_OTHER;
  }
}

// Mirrors the start class of XML_NAME in grammar.js. Every non-ASCII
// character is accepted, since the letter test is ASCII-only and the internal
// lexer rejects the name if it is not a letter after all.
static bool is_xml_name_start(int32_t c) {
  return is_alpha(c) || c == '_' || c > 127;
}

// An operator directly before one of these ends its expression, so no right
// operand can follow and the operator is postfix.
static bool is_close_or_separator(int32_t c) {
  return c == ')' || c == ']' || c == '}' || c == ',' || c == ';';
}

// We enumerate 3 types of strings that we need to handle differently:
// 1. Simple strings, `"..."` or `"""..."""`
// 2. Interpolated strings, `s"..."` or `f"..."` or `foo"..."` or foo"""...""".
// 3. Raw strings, `raw"..."`
typedef enum {
  STRING_MODE_SIMPLE,
  STRING_MODE_INTERPOLATED,
  STRING_MODE_RAW
} StringMode;

static bool scan_string_content(TSLexer *lexer, bool is_multiline, StringMode string_mode) {
  LOG("scan_string_content(%d, %d, %c)\n", is_multiline, string_mode, lexer->lookahead);
  unsigned closing_quote_count = 0;
  for (;;) {
    if (lexer->lookahead == '"') {
      advance(lexer);
      closing_quote_count++;
      if (!is_multiline) {
        lexer->result_symbol = SINGLE_LINE_STRING_END;
        lexer->mark_end(lexer);
        return true;
      }
      if (closing_quote_count >= 3 && lexer->lookahead != '"') {
        lexer->result_symbol = MULTILINE_STRING_END;
        lexer->mark_end(lexer);
        return true;
      }
    } else if (lexer->lookahead == '$' && string_mode != STRING_MODE_SIMPLE) {
      switch (string_mode) {
        case STRING_MODE_INTERPOLATED:
          lexer->result_symbol = is_multiline ? INTERPOLATED_MULTILINE_STRING_MIDDLE : INTERPOLATED_STRING_MIDDLE;
          break;
        case STRING_MODE_RAW:
          lexer->result_symbol = is_multiline ? RAW_STRING_MULTILINE_MIDDLE : RAW_STRING_MIDDLE;
          break;
        default:
          assert(false);
      }
      lexer->mark_end(lexer);
      return true;
    } else {
      closing_quote_count = 0;
      if (lexer->lookahead == '\\') {
        // Multiline strings ignore escape sequences
        if (is_multiline || string_mode == STRING_MODE_RAW) {
          // FIXME: In raw string mode, we have to jump over escaped quotes.
          advance(lexer);
          // In single-line raw strings, `\"` is not translated to `"`, but it also does
          // not close the string. Likewise, `\\` is not translated to `\`, but it does
          // stop the second `\` from stopping a double-quote from closing the string.
          if (!is_multiline && string_mode == STRING_MODE_RAW &&
            (lexer->lookahead == '"' || lexer->lookahead == '\\')) {
            advance(lexer);
          }
        } else {
          lexer->result_symbol = string_mode == STRING_MODE_SIMPLE ? SIMPLE_STRING_MIDDLE : INTERPOLATED_STRING_MIDDLE;
          lexer->mark_end(lexer);
          return true;
        }
      // During error recovery and dynamic precedence resolution, the external
      // scanner will be invoked with all valid_symbols set to true, which means
      // we will be asked to scan a string token when we are not actually in a
      // string context. Here we detect these cases and return false.
      } else if (lexer->lookahead == '\n' && !is_multiline) {
        return false;
      } else if (lexer->eof(lexer)) {
        return false;
      } else {
        advance(lexer);
      }
    }
  }
}

// Consumes a block comment body, nesting per SLS 1.4. The caller has consumed
// the leading "/*". With stop_at_newline it stops at the first newline.
// Returns whether the comment closed on the line it started on.
static bool consume_block_comment_body_ex(TSLexer *lexer, bool stop_at_newline) {
  unsigned depth = 1;
  while (depth > 0) {
    if (lexer->eof(lexer) || (stop_at_newline && lexer->lookahead == '\n')) {
      return false;
    }
    if (lexer->lookahead == '/') {
      advance(lexer);
      if (lexer->lookahead == '*') {
        advance(lexer);
        depth++;
      }
    } else if (lexer->lookahead == '*') {
      advance(lexer);
      if (lexer->lookahead == '/') {
        advance(lexer);
        depth--;
      }
    } else {
      advance(lexer);
    }
  }
  return true;
}

// Stops just past the matching "*/" (or at EOF).
static void consume_block_comment_body(TSLexer *lexer) {
  consume_block_comment_body_ex(lexer, false);
}

// Stops at a newline. Returns whether the comment ended on the line it
// started on. A comment crossing the line end means the line ends there.
static bool consume_block_comment_body_on_line(TSLexer *lexer) {
  return consume_block_comment_body_ex(lexer, true);
}

static bool finish_block_comment(TSLexer *lexer) {
  lexer->mark_end(lexer);
  lexer->result_symbol = BLOCK_COMMENT;
  LOG("    BLOCK_COMMENT\n");
  return true;
}

// The caller has consumed the leading "/*".
static bool lex_block_comment(TSLexer *lexer) {
  consume_block_comment_body(lexer);
  return finish_block_comment(lexer);
}

static bool scan_word(TSLexer *lexer, const char* const word) {
  for (uint8_t i = 0; word[i] != '\0'; i++) {
    if (lexer->lookahead != word[i]) {
      return false;
    }
    advance(lexer);
  }
  // `match_` must not match the keyword `match`.
  return !(is_alnum(lexer->lookahead) || lexer->lookahead == '_' ||
           lexer->lookahead == '$');
}

// Reads one identifier-like word into `buf`. Returns -1 when the word
// cannot be an ASCII keyword. The whole word is always consumed, so a
// failed keyword check never leaves the lexer mid-identifier.
// `underscore_tail`, when asked for, reports a final `_` that is not the
// whole word. The reference scanner reads a lone `_` as the wildcard.
static int read_word(TSLexer *lexer, char *buf, int cap,
                     bool *underscore_tail) {
  int len = 0;
  int count = 0;
  bool not_keyword = false;
  int32_t last = 0;
  while (is_alnum(lexer->lookahead) || lexer->lookahead == '_' ||
         lexer->lookahead == '$') {
    if (lexer->lookahead > 127 || len >= cap - 1) {
      not_keyword = true;
    } else {
      buf[len] = (char)lexer->lookahead;
      len++;
    }
    last = lexer->lookahead;
    count++;
    advance(lexer);
  }
  buf[len] = '\0';
  if (underscore_tail != NULL) {
    *underscore_tail = count > 1 && last == '_';
  }
  return not_keyword ? -1 : len;
}

static bool word_in(const char *word, const char *const words[],
                    unsigned count) {
  for (unsigned i = 0; i < count; i++) {
    if (strcmp(word, words[i]) == 0) {
      return true;
    }
  }
  return false;
}

// Whether a name follows the word just read, which is what makes an `end`
// tag a marker and an `open` a modifier. Block comments in between are
// transparent, as they are to the parser.
static void skip_blanks_and_block_comments(TSLexer *lexer) {
  for (;;) {
    advance_past_blanks(lexer);
    if (lexer->lookahead != '/') {
      return;
    }
    advance(lexer);
    if (lexer->lookahead != '*') {
      return;
    }
    advance(lexer);
    consume_block_comment_body(lexer);
  }
}

static bool name_follows_word(TSLexer *lexer) {
  skip_blanks_and_block_comments(lexer);
  return is_alpha(lexer->lookahead) || lexer->lookahead == '_' ||
         lexer->lookahead == '$' || lexer->lookahead == '`' ||
         lexer->lookahead > 127;
}

// The words that continue the expression before them instead of starting one.
// `if` is missing on purpose, since it does start one. A word longer than the
// buffer reads as -1, so grow the buffer along with the table.
static bool word_is_expression_tail(TSLexer *lexer) {
  static const char *const expression_tails[] = {
      "match", "catch", "finally", "else", "then",
      "do",    "yield", "while",   "with", "extends"};
  char word[sizeof "finally"];
  int len = read_word(lexer, word, (int)sizeof word, NULL);
  return len > 0 && word_in(word, expression_tails,
                            sizeof(expression_tails) /
                                sizeof(expression_tails[0]));
}

// No modifier precedes such a word, so `update match` stays a plain name. A
// definition keyword does follow one (`inline val`), which is why the two
// readers below keep their own names over the one table.
static bool modifier_word_allowed(TSLexer *lexer) {
  return !word_is_expression_tail(lexer);
}

// The right operand of an operator has to start an expression, so `??? match`
// on its own line is a statement rather than the tail of the line above.
static bool operand_word_allowed(TSLexer *lexer) {
  return !word_is_expression_tail(lexer);
}

static bool modifier_name_follows(TSLexer *lexer) {
  return name_follows_word(lexer) && modifier_word_allowed(lexer);
}

// Where a statement can start, a soft modifier is a name unless another
// modifier or a definition keyword follows it, so `opaque max 42` stays an
// infix expression. Soft modifiers in between are skipped, as in
// inModifierPosition in the reference parser.
static bool definition_follows_modifier(TSLexer *lexer) {
  static const char *const followers[] = {
      "def",      "val",       "var",       "type",     "given",
      "class",    "object",    "trait",     "enum",     "case",
      "abstract", "final",     "sealed",    "implicit", "lazy",
      "override", "private",   "protected", "inline"};
  static const char *const soft_words[] = {
      "erased", "open", "opaque", "infix", "tracked",
      "transparent", "into", "update", "consume"};
  for (;;) {
    if (!name_follows_word(lexer)) {
      return false;
    }
    char word[sizeof "transparent"];
    int len = read_word(lexer, word, (int)sizeof word, NULL);
    if (len <= 0) {
      return false;
    }
    if (word_in(word, followers, sizeof(followers) / sizeof(followers[0]))) {
      return true;
    }
    if (!word_in(word, soft_words, sizeof(soft_words) / sizeof(soft_words[0]))) {
      return false;
    }
  }
}

// `inline` also prefixes the scrutinee of `inline 1 match`, and it can end a
// modifier line whose definition is on the next one.
static bool inline_modifier_follows(TSLexer *lexer) {
  if (name_follows_word(lexer)) {
    return modifier_word_allowed(lexer);
  }
  // A scrutinee starts an expression. See canStartExprTokens in the
  // reference parser.
  if ((lexer->lookahead >= '0' && lexer->lookahead <= '9') ||
      lexer->lookahead == '"' || lexer->lookahead == '\'' ||
      lexer->lookahead == '(' || lexer->lookahead == '{' ||
      lexer->lookahead == '-') {
    return true;
  }
  if (lexer->lookahead != '\n' && lexer->lookahead != '\r') {
    return false;
  }
  while (is_space(lexer->lookahead)) {
    advance(lexer);
  }
  // Across a line break only a reserved word counts. A soft modifier there
  // would be a name too, and `val b = inline` followed by such a line is a
  // value rather than a modifier list.
  static const char *const definition_starts[] = {
      "def",     "val",       "var",    "type",     "given",    "class",
      "object",  "trait",     "enum",   "final",    "lazy",     "override",
      "private", "protected", "sealed", "abstract", "implicit"};
  char word[sizeof "transparent"];
  int len = read_word(lexer, word, (int)sizeof word, NULL);
  return len > 0 &&
         word_in(word, definition_starts,
                 sizeof(definition_starts) / sizeof(definition_starts[0]));
}

// True when `class` or `object` follows `case`, marking a definition not a
// clause. Reads the whole word so an identifier like `cobject` is not misread
// as `c` plus `object` by chained scan_word calls. Advances the lexer.
static bool is_case_definition_word(TSLexer *lexer) {
  advance_past_blanks(lexer);
  char word[sizeof "object"];
  int len = read_word(lexer, word, (int)sizeof word, NULL);
  return len > 0 &&
         (strcmp(word, "class") == 0 || strcmp(word, "object") == 0);
}

// True when the line starts a `case` clause and not a `case class`/`case
// object` definition. Advances the lexer. The caller must have called
// mark_end already, or must return false.
static bool is_case_clause_intro(TSLexer *lexer) {
  return scan_word(lexer, "case") && !is_case_definition_word(lexer);
}

// Result of looking for a comment at a layout boundary (INDENT/OUTDENT).
typedef enum {
  COMMENT_NONE,   // not a comment; the lexer may have advanced past a lone '/'
  COMMENT_LEXED,  // a block comment was lexed as BLOCK_COMMENT: return true
  COMMENT_ABORT,  // a comment starts here: give up on the layout token
  COMMENT_SAME_LINE_CODE,  // comments skipped, code follows on the same
                           // line and its column is the indentation
} CommentAtLayout;

// Comments must not affect indentation. Block comments have to be lexed
// here because the internal lexer no longer knows them.
static CommentAtLayout check_comment_at_layout(TSLexer *lexer,
                                               const bool *valid_symbols) {
  if (lexer->lookahead != '/') {
    return COMMENT_NONE;
  }
  advance(lexer);
  if (lexer->lookahead == '*' && valid_symbols[BLOCK_COMMENT]) {
    advance(lexer);
    for (;;) {
      consume_block_comment_body(lexer);
      advance_past_blanks(lexer);
      if (lexer->eof(lexer) || lexer->lookahead == '\n' ||
          lexer->lookahead == '\r') {
        finish_block_comment(lexer);
        return COMMENT_LEXED;
      }
      if (lexer->lookahead == '/') {
        advance(lexer);
        if (lexer->lookahead == '*') {
          advance(lexer);
          continue;  // another block comment on the same line
        }
        if (lexer->lookahead == '/') {
          // The extent cannot be re-marked back, so consume the trailing
          // line comment into the comment token.
          while (!lexer->eof(lexer) && lexer->lookahead != '\n') {
            advance(lexer);
          }
          finish_block_comment(lexer);
          return COMMENT_LEXED;
        }
        // A lone '/' is code. The off-by-one column is harmless.
        return COMMENT_SAME_LINE_CODE;
      }
      return COMMENT_SAME_LINE_CODE;
    }
  }
  if (lexer->lookahead == '/' || lexer->lookahead == '*') {
    return COMMENT_ABORT;
  }
  // A lone '/' is not a comment. The lexer stays advanced past it.
  return COMMENT_NONE;
}

// With the lexer just past the `/` that opens a comment (COMMENT_ABORT), skips
// that comment and any comments and blank space after it. Returns the column
// of the code that follows, or -1 at the end of the input.
static int16_t code_column_past_comments(TSLexer *lexer) {
  for (;;) {
    if (lexer->lookahead == '*') {
      advance(lexer);
      consume_block_comment_body(lexer);
    } else {
      while (!lexer->eof(lexer) && lexer->lookahead != '\n') {
        advance(lexer);
      }
    }
    while (!lexer->eof(lexer) && is_space(lexer->lookahead)) {
      advance(lexer);
    }
    if (lexer->eof(lexer)) {
      return -1;
    }
    int16_t column = (int16_t)lexer->get_column(lexer);
    if (lexer->lookahead != '/') {
      return column;
    }
    advance(lexer);
    if (lexer->lookahead != '/' && lexer->lookahead != '*') {
      return column;  // a lone '/' is code
    }
  }
}

// Skips a delimited body (a string or a back-ticked identifier) whose opening
// delimiter the caller has consumed. Stops after the closing `close` or at
// EOL/EOF. With escapes, a backslash escapes the next character.
static void skip_delimited(TSLexer *lexer, int32_t close, bool escapes) {
  while (!lexer->eof(lexer) && lexer->lookahead != close &&
         lexer->lookahead != '\n') {
    if (escapes && lexer->lookahead == '\\') {
      advance(lexer);
    }
    advance(lexer);
  }
  if (lexer->lookahead == close) {
    advance(lexer);
  }
}

// After an opening `'`. A character literal reveals no code and returns 0. A
// quote reveals its first character, which the caller still needs for bracket
// depth, so that character is returned instead.
static int32_t skip_char_or_quote_tail(TSLexer *lexer) {
  if (lexer->lookahead == '\\') {
    advance(lexer);
    if (!lexer->eof(lexer) && lexer->lookahead != '\n') {
      advance(lexer);
    }
    if (lexer->lookahead == '\'') {
      advance(lexer);
    }
    return 0;
  }
  if (lexer->eof(lexer) || lexer->lookahead == '\n') {
    return 0;
  }
  int32_t quoted = lexer->lookahead;
  advance(lexer);
  if (lexer->lookahead == '\'') {
    advance(lexer);  // a character literal: `quoted` was not code
    return 0;
  }
  return quoted;
}

// Whether the rest of the line holds only blanks and comments. A comment
// running past the line end still counts as blank because comments are
// transparent to scalac, but code after a closed block comment does not.
static bool rest_of_line_is_blank_or_comments(TSLexer *lexer) {
  for (;;) {
    advance_past_blanks(lexer);
    if (lexer->eof(lexer) || lexer->lookahead == '\n' ||
        lexer->lookahead == '\r') {
      return true;
    }
    if (lexer->lookahead != '/') {
      return false;
    }
    advance(lexer);
    if (lexer->lookahead == '/') {
      while (!lexer->eof(lexer) && lexer->lookahead != '\n') {
        advance(lexer);
      }
      return true;
    }
    if (lexer->lookahead != '*') {
      return false;  // a lone '/' is code
    }
    advance(lexer);
    if (!consume_block_comment_body_on_line(lexer)) {
      return true;  // the comment runs past the line end
    }
  }
}

// scalac's followingIsLambdaAfterColon. When the body starts on this line,
// *body_column is set to its column. scalac takes such a lambda only after
// an expression outside parentheses, and the caller tells with `same_line`.
// A case clause it takes anywhere.
static bool colon_lambda_follows(TSLexer *lexer, int16_t region_width,
                                 bool same_line, int16_t *body_column) {
  *body_column = -1;
  if (lexer->lookahead == 'c') {
    int16_t column = (int16_t)lexer->get_column(lexer);
    char word[sizeof "case"];
    if (read_word(lexer, word, (int)sizeof word, NULL) == 4 &&
        strcmp(word, "case") == 0) {
      *body_column = (int16_t)(column | CASE_INDENT_FLAG);
      return true;
    }
  } else if (lexer->lookahead == '(' || lexer->lookahead == '[') {
    int32_t open = lexer->lookahead;
    int32_t close = open == '(' ? ')' : ']';
    int depth = 0;
    do {
      if (lexer->lookahead == open) {
        depth++;
      } else if (lexer->lookahead == close) {
        depth--;
      }
      advance(lexer);
    } while (depth > 0 && !lexer->eof(lexer));
  } else if (is_alpha(lexer->lookahead) || lexer->lookahead == '_' ||
             lexer->lookahead == '$') {
    char word[2];
    read_word(lexer, word, (int)sizeof word, NULL);
  } else {
    return false;
  }
  advance_past_blanks(lexer);
  if (lexer->lookahead == '?') {
    advance(lexer);
  }
  if (lexer->lookahead == 0x21D2) {
    advance(lexer);
  } else {
    if (lexer->lookahead != '=') {
      return false;
    }
    advance(lexer);
    if (lexer->lookahead != '>') {
      return false;
    }
    advance(lexer);
  }
  if (is_op_char(lexer->lookahead)) {
    return false;
  }
  if (!rest_of_line_is_blank_or_comments(lexer)) {
    if (!same_line) {
      return false;
    }
    *body_column = (int16_t)lexer->get_column(lexer);
    return true;
  }
  for (;;) {
    if (lexer->eof(lexer)) {
      return true;
    }
    if (lexer->lookahead == '\r') {
      advance(lexer);
    }
    if (lexer->lookahead != '\n') {
      return false;
    }
    advance(lexer);
    int16_t width = 0;
    while (lexer->lookahead == ' ' || lexer->lookahead == '\t') {
      advance(lexer);
      width++;
    }
    if (!lexer->eof(lexer) && lexer->lookahead != '\n' &&
        lexer->lookahead != '\r') {
      return width > region_width;
    }
  }
}

// Whether a real operand follows the operator. Comments and line breaks are
// transparent, so scalac reads the next real token across them. A comment-only
// tail to EOF, a closing delimiter and a list separator are all no operand.
static bool has_operand(TSLexer *lexer) {
  for (;;) {
    if (lexer->eof(lexer)) {
      return false;
    }
    if (is_space(lexer->lookahead)) {
      advance(lexer);
      continue;
    }
    if (lexer->lookahead != '/') {
      return !is_close_or_separator(lexer->lookahead);
    }
    advance(lexer);
    if (lexer->lookahead == '/') {
      while (!lexer->eof(lexer) && lexer->lookahead != '\n') {
        advance(lexer);
      }
      continue;
    }
    if (lexer->lookahead != '*') {
      return true;  // a lone '/' is code
    }
    advance(lexer);
    consume_block_comment_body(lexer);
  }
}

// Reads the run of opchars at the lookahead into `op`. Only the first 3 are
// kept, since a longer run is never a symbolic keyword. Returns the full
// length and advances the lexer past the run.
static int read_op_chars(TSLexer *lexer, char op[4]) {
  int len = 0;
  while (is_op_char(lexer->lookahead)) {
    if (len < 3) {
      op[len] = (char)lexer->lookahead;
    }
    len++;
    advance(lexer);
  }
  op[len < 3 ? len : 3] = '\0';
  return len;
}

// The keywords made of opchars, `<%` aside, which is Scala 2 only. Each lexes
// as its own token and never as an identifier, so the leading infix test,
// which asks for an identifier, always rejects one.
// See: https://docs.scala-lang.org/scala3/reference/syntax.html#regular-keywords
static bool is_symbolic_keyword(const char *op, int len) {
  switch (len) {
    case 1:
      return op[0] == '=' || op[0] == ':' || op[0] == '#' || op[0] == '@';
    case 2:
      return (op[0] == '=' && op[1] == '>') ||
             (op[0] == '<' && (op[1] == '-' || op[1] == ':' || op[1] == '%')) ||
             (op[0] == '>' && op[1] == ':');
    case 3:
      return (op[0] == '?' && op[1] == '=' && op[2] == '>') ||
             (op[0] == '=' && op[1] == '>' && op[2] == '>');
    default:
      return false;
  }
}

// The operator names that can start an expression. Every other one is binary,
// so it leaves no operand for the operator ahead of it. See isUnary in the
// reference compiler.
static bool is_unary_op(const char *op, int len) {
  return len == 1 &&
         (op[0] == '-' || op[0] == '+' || op[0] == '~' || op[0] == '!');
}

// Blanks and then something that can be the right operand.
static bool operand_follows(TSLexer *lexer) {
  if (!advance_past_blanks(lexer) || !has_operand(lexer)) {
    return false;
  }
  if (is_op_char(lexer->lookahead)) {
    char op[4] = {0};
    int len = read_op_chars(lexer, op);
    // This also covers the symbolic keywords, none of which is unary.
    return is_unary_op(op, len);
  }
  return operand_word_allowed(lexer);
}

// The right operand of a leading infix operator alone on its line, at column
// `op_column`. As in scalac's isLeadingInfixOperator, the next line must not
// be blank, must be at least as deep as the operator, and must start an
// operand.
static bool operand_on_next_line(TSLexer *lexer, uint32_t op_column) {
  if (lexer->lookahead == '\r') {
    advance(lexer);
  }
  if (lexer->lookahead == '\n') {
    advance(lexer);
  }
  uint32_t width = 0;
  while (lexer->lookahead == ' ' || lexer->lookahead == '\t') {
    advance(lexer);
    width++;
  }
  if (lexer->eof(lexer) || lexer->lookahead == '\n' ||
      lexer->lookahead == '\r' || width < op_column || !has_operand(lexer)) {
    return false;
  }
  if (is_op_char(lexer->lookahead)) {
    char op[4] = {0};
    int len = read_op_chars(lexer, op);
    return is_unary_op(op, len);
  }
  return operand_word_allowed(lexer);
}

// Returns true if the lookahead starts a leading infix operator — a symbolic
// operator or back-ticked identifier followed by whitespace and then an
// operand. Such a line is a continuation of the previous expression, so
// neither AUTOMATIC_SEMICOLON nor OUTDENT should fire ahead of it. Advances
// the lexer; the caller must not rely on position. A name ending in operator
// characters is one too, but it is left out here because the OUTDENT caller
// reads a word of its own right after this call. `alone`, when asked for,
// reports an operator alone on its line, whose operand is on the next one.
static bool is_leading_infix_continuation(TSLexer *lexer, bool *alone) {
  if (alone != NULL) {
    *alone = false;
  }
  if (is_op_char(lexer->lookahead)) {
    uint32_t column = lexer->get_column(lexer);
    char op[4] = {0};
    int len = read_op_chars(lexer, op);
    if (is_symbolic_keyword(op, len)) {
      return false;
    }
    // An operator alone on its line takes its operand from the next one.
    if (lexer->lookahead == '\n' || lexer->lookahead == '\r') {
      if (alone != NULL) {
        *alone = true;
      }
      return operand_on_next_line(lexer, column);
    }
    return operand_follows(lexer);
  }
  if (lexer->lookahead == '`') {
    advance(lexer);
    while (lexer->lookahead != '`' && !lexer->eof(lexer)) {
      advance(lexer);
    }
    if (lexer->lookahead != '`') {
      return false;
    }
    advance(lexer);
    return operand_follows(lexer);
  }
  return false;
}

// The region test of scalac's isLeadingInfixOperator, for the region at
// `index`. It is only applied to an operator alone on its line or to case
// clauses, since a definition body cannot take the operator once it closes.
static bool region_keeps_operator(Scanner *scanner, uint32_t index,
                                  int16_t width, bool alone) {
  int16_t entry = scanner->indents.contents[index];
  int16_t outer =
      index >= 1 ? indent_width(scanner->indents.contents[index - 1]) : -1;
  return !(alone || (entry & (CASE_INDENT_FLAG | CASE_BODY_FLAG))) ||
         width > outer;
}

// Walks the rest of the line, tracking bracket depth and skipping strings,
// characters, back-ticks and comments. Reports whether the line ends in a
// depth-0 `then`/`do`, whether one appears at all, whether it carries a
// depth-0 `=>` (Scala 2 `⇒`), and whether a depth-0 `<-` comes before it.
typedef struct {
  bool ends_conditional;
  bool has_conditional_end;
  bool has_case_arrow;
  bool closes_bracket;
  bool generator_first;
} LineScan;

static LineScan scan_rest_of_line(TSLexer *lexer) {
  int depth = 0;
  LineScan r = {false, false, false, false, false};
  while (!lexer->eof(lexer) && lexer->lookahead != '\n' &&
         lexer->lookahead != '\r') {
    int32_t c = lexer->lookahead;
    if (c == ' ' || c == '\t') {
      advance(lexer);
    } else if (c == '(' || c == '[' || c == '{') {
      depth++;
      r.ends_conditional = false;
      advance(lexer);
    } else if (c == ')' || c == ']' || c == '}') {
      depth--;
      if (depth < 0) {
        r.closes_bracket = true;
      }
      r.ends_conditional = false;
      advance(lexer);
    } else if (c == '"' || c == '`') {
      // A string or a back-ticked identifier; only a string honours escapes.
      r.ends_conditional = false;
      advance(lexer);
      skip_delimited(lexer, c, c == '"');
    } else if (c == '\'') {
      r.ends_conditional = false;
      advance(lexer);
      int32_t quoted = skip_char_or_quote_tail(lexer);
      if (quoted == '(' || quoted == '[' || quoted == '{') {
        depth++;
      } else if (quoted == ')' || quoted == ']' || quoted == '}') {
        depth--;
      }
    } else if (c == '/') {
      advance(lexer);
      if (lexer->lookahead == '/') {
        break;  // rest of the line is a comment
      }
      if (lexer->lookahead == '*') {
        advance(lexer);
        if (!consume_block_comment_body_on_line(lexer)) {
          break;  // the comment runs past the line end
        }
      } else {
        r.ends_conditional = false;  // a lone '/' is code
      }
    } else if (c == 0x21D2) {  // `⇒`, the Scala 2 spelling of `=>`
      if (depth == 0) {
        r.has_case_arrow = true;
      }
      r.ends_conditional = false;
      advance(lexer);
    } else if (is_op_char(c)) {
      bool starts_eq = c == '=';
      bool starts_lt = c == '<';
      advance(lexer);
      bool second_gt = lexer->lookahead == '>';
      bool second_minus = lexer->lookahead == '-';
      int extra = 0;
      while (is_op_char(lexer->lookahead)) {
        advance(lexer);
        extra++;
      }
      // A plain `=>` at depth 0, not `==>` or `=>>`.
      if (depth == 0 && starts_eq && second_gt && extra == 1) {
        r.has_case_arrow = true;
      }
      if (depth == 0 && starts_lt && second_minus && extra == 1 &&
          !r.has_case_arrow) {
        r.generator_first = true;
      }
      r.ends_conditional = false;
    } else if (is_word_start(c)) {
      char word[sizeof "then"];
      int len = read_word(lexer, word, (int)sizeof word, NULL);
      r.ends_conditional = depth == 0 && len > 0 &&
                           (strcmp(word, "then") == 0 || strcmp(word, "do") == 0);
      r.has_conditional_end |= r.ends_conditional;
    } else {
      r.ends_conditional = false;
      advance(lexer);
    }
  }
  return r;
}

// Consumes `digit (digit | '_' digit)*`. Sets *saw_sep if a separator appears.
static bool consume_digit_group(TSLexer *lexer, bool *saw_sep) {
  if (lexer->lookahead < '0' || lexer->lookahead > '9') {
    return false;
  }
  advance(lexer);
  for (;;) {
    if (lexer->lookahead >= '0' && lexer->lookahead <= '9') {
      advance(lexer);
    } else if (lexer->lookahead == '_') {
      advance(lexer);
      if (lexer->lookahead < '0' || lexer->lookahead > '9') {
        return false;
      }
      if (saw_sep) {
        *saw_sep = true;
      }
      advance(lexer);
    } else {
      return true;
    }
  }
}

// Lexes a floating point literal whose integer part uses digit separators, e.g.
// `1_000.5`. The internal regex cannot. After an underscore-containing group
// its DFA loses the transition to the following `.`.
static bool scan_float_with_separator(TSLexer *lexer) {
  bool int_sep = false;
  if (!consume_digit_group(lexer, &int_sep)) {
    return false;
  }
  // Only the integer-part separator is ours. Without one the internal lexer
  // lexes the number, so bail before walking the fraction and exponent.
  if (!int_sep) {
    return false;
  }
  bool is_float = false;
  if (lexer->lookahead == '.') {
    advance(lexer);
    if (!consume_digit_group(lexer, NULL)) {
      return false;
    }
    is_float = true;
  }
  if (lexer->lookahead == 'e' || lexer->lookahead == 'E') {
    advance(lexer);
    if (lexer->lookahead == '+' || lexer->lookahead == '-') {
      advance(lexer);
    }
    if (!consume_digit_group(lexer, NULL)) {
      return false;
    }
    is_float = true;
  }
  if (lexer->lookahead == 'd' || lexer->lookahead == 'D' ||
      lexer->lookahead == 'f' || lexer->lookahead == 'F') {
    advance(lexer);
    is_float = true;
  }
  // A bare integer with separators (`1_000`) is the internal lexer's job.
  if (!is_float) {
    return false;
  }
  lexer->mark_end(lexer);
  lexer->result_symbol = FLOATING_POINT_WITH_SEPARATORS;
  return true;
}

static inline void debug_indents(Scanner *scanner) {
  LOG("    indents(%d): ", scanner->indents.size);
  for (unsigned i = 0; i < scanner->indents.size; i++) {
    LOG("%d ", scanner->indents.contents[i]);
  }
  LOG("\n");
}

static bool scan_impl(void *payload, TSLexer *lexer,
                      const bool *valid_symbols);

bool tree_sitter_scala_external_scanner_scan(void *payload, TSLexer *lexer,
                                             const bool *valid_symbols) {
  Scanner *scanner = (Scanner *)payload;
  bool res = scan_impl(payload, lexer, valid_symbols);
  // Track whether the last returned token was a fewer-braces colon. Comments
  // in between keep the flag. A false return does not persist state anyway.
  if (res) {
    if (lexer->result_symbol == COLON_EOL) {
      scanner->after_colon_eol = 1;
    } else if (lexer->result_symbol != BLOCK_COMMENT) {
      scanner->after_colon_eol = 0;
      scanner->lambda_column = lexer->result_symbol == CONTROL_TAIL_GATE
                                   ? AFTER_CONTROL_TAIL
                                   : -1;
    }
  }
  return res;
}

static bool scan_impl(void *payload, TSLexer *lexer,
                      const bool *valid_symbols) {
  #ifdef DEBUG
  {
    if (valid_symbols[ERROR_SENTINEL]) {
      LOG("entering tree_sitter_scala_external_scanner_scan. ERROR_SENTINEL is valid\n");
    } else {
      char debug_str[1024] = "entering tree_sitter_scala_external_scanner_scan valid symbols: ";
      for (unsigned i = 0; i < ERROR_SENTINEL; i++) {
        if (valid_symbols[i]) {
          strcat(debug_str, token_name[i]);
          strcat(debug_str, ", ");
        }
      }
      strcat(debug_str, "\n");
      LOG("%s", debug_str);
    }
  }
  #endif

  // The `>` of a using directive. It is immediate after the `//`, so this has
  // to run before the blanks are skipped below.
  if (valid_symbols[USING_DIRECTIVE_START] && !valid_symbols[ERROR_SENTINEL] &&
      lexer->lookahead == '>') {
    advance(lexer);
    lexer->mark_end(lexer);
    advance_past_blanks(lexer);
    if (!scan_word(lexer, "using")) {
      return false;
    }
    lexer->result_symbol = USING_DIRECTIVE_START;
    LOG("    USING_DIRECTIVE_START\n");
    return true;
  }

  // The grammar takes this `?` only in front of a type lambda, so the bracket
  // has to be here before the word is handed over. The blanks are skipped
  // rather than advanced, which keeps them out of the token.
  if (valid_symbols[WILDCARD_BOUND_START] && !valid_symbols[ERROR_SENTINEL]) {
    while (lexer->lookahead == ' ' || lexer->lookahead == '\t') {
      skip(lexer);
    }
  }
  if (valid_symbols[WILDCARD_BOUND_START] && !valid_symbols[ERROR_SENTINEL] &&
      lexer->lookahead == '?') {
    advance(lexer);
    lexer->mark_end(lexer);
    advance_past_blanks(lexer);
    if (lexer->lookahead != '<' && lexer->lookahead != '>') {
      return false;
    }
    advance(lexer);
    if (lexer->lookahead != ':') {
      return false;
    }
    advance(lexer);
    advance_past_blanks(lexer);
    if (lexer->lookahead != '[') {
      return false;
    }
    lexer->result_symbol = WILDCARD_BOUND_START;
    LOG("    WILDCARD_BOUND_START\n");
    return true;
  }

  Scanner *scanner = (Scanner *)payload;
  int16_t prev = scanner->indents.size > 0 ? *array_back(&scanner->indents) : -1;
  int16_t prev_width = indent_width(prev);
  // scalac measures a case clause's body against the case region, which the
  // stack holds for indented cases only: braces push no region, so in braces
  // the body opens no region either.
  bool case_body_start = valid_symbols[CASE_BODY_INDENT] &&
                         !valid_symbols[ERROR_SENTINEL] && prev != -1 &&
                         (prev & CASE_INDENT_FLAG);
  bool indent_valid = valid_symbols[INDENT] || case_body_start;
  int16_t newline_count = 0;
  int16_t indentation_size = 0;

  while (is_space(lexer->lookahead)) {
    if (lexer->lookahead == '\n') {
      newline_count++;
      indentation_size = 0;
    }
    else {
      indentation_size++;
    }
    skip(lexer);
  }

  // The body of a same-line colon lambda opens a region here. It closes at
  // the line end below. Its width is the enclosing one, which a case body
  // on the next line has to pass.
  if (scanner->lambda_column >= 0 && valid_symbols[INDENT] &&
      !valid_symbols[ERROR_SENTINEL] && newline_count == 0 &&
      lexer->get_column(lexer) ==
          (uint32_t)indent_width(scanner->lambda_column)) {
    int16_t entry = (int16_t)((prev_width < 0 ? 0 : prev_width) |
                              LAMBDA_LINE_FLAG |
                              (scanner->lambda_column & CASE_INDENT_FLAG));
    array_push(&scanner->indents, entry);
    lexer->result_symbol = INDENT;
    LOG("    INDENT (same-line lambda)\n");
    return true;
  }

  // COMMA_OUTDENT is a distinct token so tree-sitter only makes it valid
  // where comma termination is expected (colon_argument,
  // _indentable_expression).
  if (valid_symbols[COMMA_OUTDENT] && lexer->lookahead == ',' && prev != -1) {
    lexer->mark_end(lexer);
    // Error recovery makes every symbol valid, so keep the eager pop there.
    if (!valid_symbols[ERROR_SENTINEL]) {
      advance(lexer);
      bool ends_line = false;
      for (;;) {
        advance_past_blanks(lexer);
        if (lexer->eof(lexer) || lexer->lookahead == '\n' ||
            lexer->lookahead == '\r') {
          ends_line = true;
          break;
        }
        if (lexer->lookahead != '/') {
          break;
        }
        advance(lexer);
        if (lexer->lookahead == '/') {
          ends_line = true;  // line comment runs to the line end
          break;
        }
        if (lexer->lookahead != '*') {
          break;  // a lone '/' is code
        }
        advance(lexer);
        consume_block_comment_body(lexer);
      }
      // POSTFIX_OP is offered only where an operand just ended, so the comma
      // separates arguments rather than continuing a list of names. The closer
      // catches what is left, where no operand ended before the comma.
      if (!ends_line && !valid_symbols[POSTFIX_OP] &&
          !scan_rest_of_line(lexer).closes_bracket) {
        return false;
      }
      // scalac closes an indentation region at a comma only inside brackets.
      // A comma after a parent in an `extends` clause, where `with` or
      // `derives` could come instead, separates parents: with the next
      // parent on a deeper line, as `extends A,` + `B:` inside `object O:`,
      // the region stays open.
      if (ends_line && (valid_symbols[WITH] || valid_symbols[DERIVES]) &&
          next_line_column(lexer) > prev_width) {
        return false;
      }
    }
    if (scanner->indents.size > 0) {
      array_pop(&scanner->indents);
    }
    lexer->result_symbol = COMMA_OUTDENT;
    return true;
  }

  // Closes a same-width case region mid-cascade after a deeper region popped and
  // the line sits at this region's width. It stays open only for another `case`
  // clause, and returning false is safe because `case` is the only token that can
  // follow. The column check guards against a stale last_indentation_size when
  // intervening states emit no external token. Mid-cascade the scan starts at
  // the line's first token, so a scan that crossed a line break is on a later
  // line, which can share the column by chance.
  if (valid_symbols[OUTDENT] && !valid_symbols[ERROR_SENTINEL] &&
      newline_count == 0 && scanner->last_indentation_size != -1 &&
      at_case_region_width(prev, scanner->last_indentation_size) &&
      (lexer->eof(lexer)
           ? scanner->last_column == -1
           : (int16_t)lexer->get_column(lexer) == scanner->last_column)) {
    lexer->mark_end(lexer);
    if (is_case_clause_intro(lexer)) {
      return false;
    }
    array_pop(&scanner->indents);
    LOG("    pop\n");
    LOG("    OUTDENT (same-width case region, cascade)\n");
    lexer->result_symbol = OUTDENT;
    return true;
  }

  // Before advancing the lexer, check if we can double outdent
  if (
      valid_symbols[OUTDENT] &&
      (
        lexer->lookahead == 0 ||
        (
          prev != -1 &&
          (
            lexer->lookahead == ')' ||
            lexer->lookahead == ']' ||
            lexer->lookahead == '}'
          )
        ) ||
        (
          scanner->last_indentation_size != -1 &&
          prev != -1 &&
          scanner->last_indentation_size < prev_width
        ) ||
        // A same-line lambda under the regions closed at this line end.
        (
          scanner->last_indentation_size != -1 &&
          prev != -1 && (prev & LAMBDA_LINE_FLAG) && newline_count == 0 &&
          (lexer->eof(lexer)
               ? scanner->last_column == -1
               : (int16_t)lexer->get_column(lexer) == scanner->last_column)
        )
      )
  ) {
    if (scanner->indents.size > 0) {
        array_pop(&scanner->indents);
    }
    LOG("    pop\n");
    LOG("    OUTDENT\n");
    lexer->result_symbol = OUTDENT;
    return true;
  }
  scanner->last_indentation_size = -1;

  // True when the line is deeper than the current region. An empty stack has
  // prev_width == -1, so any width counts as deeper. A same-width line right
  // after a fewer-braces colon also opens a block (the body may sit there).
  bool indent_geometry =
      indentation_size > prev_width ||
      (scanner->after_colon_eol && indentation_size == prev_width);
  if (
      indent_valid &&
      newline_count > 0 &&
      // Where an argument can be a lone case clause, the indent opens only
      // that clause.
      (!valid_symbols[NAME_GATE] || lexer->lookahead == 'c') &&
      // An indented block cannot start with a closing delimiter, e.g. the
      // `}` after an empty-bodied lambda: `foo { x =>` + newline + `}`.
      lexer->lookahead != '}' &&
      lexer->lookahead != ')' &&
      lexer->lookahead != ']' &&
      (
        indent_geometry ||
        // A comment at exactly the region width can hide a deeper line
        // behind it. Probe it and let the code's column decide below.
        (indentation_size == prev_width && lexer->lookahead == '/')
      )
  ) {
    lexer->mark_end(lexer);
    switch (check_comment_at_layout(lexer, valid_symbols)) {
      case COMMENT_LEXED: return true;
      case COMMENT_ABORT: return false;
      case COMMENT_SAME_LINE_CODE: {
        // The line's content starts after the comment; its column is the
        // effective indentation (`if x then` + `  /* c */ body`).
        int16_t effective = (int16_t)lexer->get_column(lexer);
        if (effective > prev_width) {
          indentation_size = effective;
          break;
        }
        // The code does not open a block after all, so lex the comment.
        return finish_block_comment(lexer);
      }
      case COMMENT_NONE:
        if (!indent_geometry) {
          return false;  // entered only to probe a comment; this is code
        }
        break;
    }
    // An indented block cannot start with else/catch/finally, nor with
    // yield/do, which belong to an enclosing `for (...)` whose body is also
    // indentable. Read the word whole so a partial match cannot mislead.
    int16_t entry = indentation_size;
    switch (lexer->lookahead) {
      case 'e': case 'c': case 'f': case 'y': case 'd': {
        static const char *const block_opening_stoppers[] = {
            "else", "catch", "finally", "yield", "do"};
        char word[sizeof "finally"];
        int len = read_word(lexer, word, (int)sizeof word, NULL);
        if (valid_symbols[NAME_GATE] &&
            !(len == 4 && strcmp(word, "case") == 0)) {
          return false;
        }
        if (len > 0 &&
            word_in(word, block_opening_stoppers,
                    sizeof(block_opening_stoppers) /
                        sizeof(block_opening_stoppers[0]))) {
          // The keyword belongs to an enclosing construct. Where its gate is
          // valid and the word is a gated one, emit it (zero width: mark_end
          // ran above) so the keyword can shift; otherwise no block opens
          // here. `do` stays ungated: it can start a statement, and gate
          // validity blends in from unrelated GLR forks.
          static const char *const gated_stoppers[] = {"else", "catch",
                                                       "finally", "yield"};
          if (valid_symbols[CONTROL_TAIL_GATE] &&
              word_in(word, gated_stoppers,
                      sizeof(gated_stoppers) / sizeof(gated_stoppers[0]))) {
            lexer->result_symbol = CONTROL_TAIL_GATE;
            return true;
          }
          return false;
        }
        // scalac's trivial end. After a colon at the end of a line, a line
        // that starts with an end marker closes an empty body.
        if (scanner->after_colon_eol && valid_symbols[AUTOMATIC_SEMICOLON] &&
            len == 3 && strcmp(word, "end") == 0 && name_follows_word(lexer)) {
          scanner->statement_indent = indentation_size;
          lexer->result_symbol = AUTOMATIC_SEMICOLON;
          return true;
        }
        // The same-width `case` close at the bottom of scan() compares the
        // line with the enclosing region, but the `match` may not sit at that
        // region's width: at top level the stack is empty, and braces push no
        // region, so in `object O:` + `def f = {` + `v match` + `case ...`
        // the `match` and its cases share a column the stack never saw. Flag
        // the region here instead. In a case region every line at its width
        // is another clause, so the flag only matters where the clauses end,
        // as at `end match`. The arrow rules out an enum `case Foo`, which
        // has none and must not open a case region.
        if (len == 4 &&
            strcmp(word, "case") == 0 && !is_case_definition_word(lexer)) {
          // A case body cannot start with a case clause: after `case 0 =>`
          // the line is the next clause, even one whose pattern runs onto
          // later lines, as `case '[` + `type t` + `] =>`.
          if (case_body_start) {
            return false;
          }
          if (scan_rest_of_line(lexer).has_case_arrow) {
            entry |= CASE_INDENT_FLAG;
          }
        }
        break;
      }
      case '(':
        // scalac reads a deeper line that starts with `(` as a continuation.
        // Where a definition can follow but an expression cannot, this is the
        // next clause of an extension, as `extension (x: A)` + `(using B)`.
        if (valid_symbols[INFIX_MODIFIER] &&
            !valid_symbols[SIMPLE_STRING_START]) {
          return false;
        }
        break;
      case '|':
      case '&':
        // Nor with a leading `|`/`&` infix operator, which continues the
        // previous expression. Only these two run here, and not after a colon,
        // where the line can only be the body.
        if (!scanner->after_colon_eol && is_leading_infix_continuation(lexer, NULL)) {
          return false;
        }
        break;
      default:
        break;
    }
    if (case_body_start) {
      entry |= CASE_BODY_FLAG;
    }
    array_push(&scanner->indents, entry);
    scanner->statement_indent = indentation_size;
    lexer->result_symbol = case_body_start ? CASE_BODY_INDENT : INDENT;
    LOG("    INDENT\n");
    return true;
  }

  // This saves the indentation_size and newline_count so it can be used
  // in subsequent calls for multiple outdent or auto-semicolon.
  // A same-width case region also closes on a line at its own width when
  // that line does not start another `case` clause.
  bool case_region_close =
      newline_count > 0 && at_case_region_width(prev, indentation_size);
  bool lambda_close =
      newline_count > 0 && prev != -1 && (prev & LAMBDA_LINE_FLAG);
  if (valid_symbols[OUTDENT] &&
      (lexer->lookahead == 0 ||
      (
        newline_count > 0 &&
        prev != -1 &&
        indentation_size < prev_width
      ) ||
      case_region_close || lambda_close
      )
  ) {
    lexer->mark_end(lexer);
    bool past_comments = false;
    switch (check_comment_at_layout(lexer, valid_symbols)) {
      case COMMENT_LEXED: return true;
      case COMMENT_ABORT: {
        // A comment is lexed before the region closes, so it lands inside
        // the region. For a case body, close the region before the comment
        // when the code after it is outside the body too, so a comment at
        // the `case` column sits between the clauses.
        if (prev == -1 || !(prev & CASE_BODY_FLAG)) {
          return false;
        }
        int16_t column = code_column_past_comments(lexer);
        if (column != -1 && column >= prev_width) {
          return false;
        }
        past_comments = true;
        if (column != -1) {
          indentation_size = column;
        }
        break;
      }
      case COMMENT_SAME_LINE_CODE: {
        // The line's content starts after the comment; its column is the
        // effective indentation (` /** doc */ override def f...` inside a
        // braced body must not close the region at the comment's column).
        int16_t effective = (int16_t)lexer->get_column(lexer);
        if (effective < prev_width) {
          indentation_size = effective;
          break;
        }
        // Not an outdent after all. The automatic semicolon has its own
        // suppression rules, so lex the comment and let the next scan
        // decide, carrying the newline through the recovery below.
        scanner->last_newline_count = newline_count;
        scanner->last_column = effective;
        scanner->last_char = (int16_t)(lexer->lookahead & 0x7FFF);
        return finish_block_comment(lexer);
      }
      case COMMENT_NONE: break;
    }
    scanner->last_indentation_size = indentation_size;
    scanner->last_newline_count = newline_count;
    if (lexer->eof(lexer)) {
      scanner->last_column = -1;
      scanner->last_char = 0;
    } else {
      scanner->last_column = (int16_t)lexer->get_column(lexer);
      scanner->last_char = (int16_t)(lexer->lookahead & 0x7FFF);
    }
    // Keep the indented block open when the next line starts with a leading
    // infix operator, which continues the previous expression. But a line
    // ending in depth-0 `then`/`do` closes the regions up to its conditional.
    bool alone = false;
    bool infix = lexer->lookahead != 0 &&
                 is_leading_infix_continuation(lexer, &alone) &&
                 !scan_rest_of_line(lexer).ends_conditional;
    uint32_t top = scanner->indents.size - 1;
    if (infix && !lambda_close &&
        region_keeps_operator(scanner, top, indentation_size, alone)) {
      return false;
    }
    // scalac closes a case body's region here, but the operator then
    // continues the body's expression when the case region keeps it, so the
    // body takes the operator, as `case _ =>` + `  b` + `|| c` reads `b || c`.
    if (infix && (scanner->indents.contents[top] & CASE_BODY_FLAG) &&
        top >= 1 &&
        region_keeps_operator(scanner, top - 1, indentation_size, alone)) {
      return false;
    }
    // A same-width `case` line continues the case region instead.
    if (case_region_close && !lambda_close && is_case_clause_intro(lexer)) {
      return false;
    }
    // The cascade of outdents stops at the region that keeps the operator.
    if (infix && top >= 1 &&
        indentation_size < indent_width(scanner->indents.contents[top - 1]) &&
        region_keeps_operator(scanner, top - 1, indentation_size, alone)) {
      scanner->last_indentation_size = -1;
    }
    // The comment comes next, so the line's saved position is not the
    // current one: its other regions close after the comment.
    if (past_comments) {
      scanner->last_indentation_size = -1;
    }
    if (scanner->indents.size > 0) {
      array_pop(&scanner->indents);
    }
    LOG("    pop\n");
    LOG("    OUTDENT\n");
    lexer->result_symbol = OUTDENT;
    return true;
  }

  // This scan did not measure the line's indentation when the count below
  // is recovered, so that case takes the saved column.
  int16_t line_indent = indentation_size;

  // Recover newline_count from the outdent reset. Skipped when this scan
  // crossed a newline itself, because the saved count belongs to an
  // earlier line at the same column.
  // Nothing to recover when the count is zero, and get_column costs a rescan
  // of the line, so gate the whole test on it.
  if (scanner->last_newline_count > 0) {
    bool is_eof = lexer->eof(lexer);
    if (
        (is_eof && scanner->last_column == -1) ||
        (!is_eof && newline_count == 0 &&
         (int16_t)(lexer->lookahead & 0x7FFF) == scanner->last_char &&
         lexer->get_column(lexer) == (uint32_t)scanner->last_column)
    ) {
      newline_count += scanner->last_newline_count;
      if (!is_eof) {
        line_indent = scanner->last_column;
      }
    }
  }
  scanner->last_newline_count = 0;

  // END_KEYWORD is only valid right after the semicolon the grammar puts
  // in front of a marker. Emit it when the tag word confirms the marker
  // shape.
  if (valid_symbols[END_KEYWORD] && !valid_symbols[ERROR_SENTINEL] &&
      (lexer->lookahead == 'e' || lexer->lookahead == ';')) {
    // scalac takes a marker after any run of separators (statSepOrEnd), so
    // lines of semicolons before one are skipped like blanks.
    bool line_start = true;
    while (lexer->lookahead == ';' || is_space(lexer->lookahead)) {
      if (lexer->lookahead == ';') {
        line_start = false;
      } else if (lexer->lookahead == '\n') {
        line_start = true;
      }
      skip(lexer);
    }
    if (line_start && scan_word(lexer, "end") && name_follows_word(lexer)) {
      lexer->mark_end(lexer);
      lexer->result_symbol = END_KEYWORD;
      return true;
    }
    return false;
  }

  // Runs before the plain semicolon below, so the header break wins where the
  // parser offers it.
  if (valid_symbols[DEF_SEMICOLON] && !valid_symbols[ERROR_SENTINEL] &&
      newline_count > 0 &&
      (lexer->lookahead == '(' || lexer->lookahead == '[' ||
       lexer->lookahead == ':')) {
    lexer->mark_end(lexer);
    lexer->result_symbol = DEF_SEMICOLON;
    LOG("    DEF_SEMICOLON\n");
    return true;
  }

  if (valid_symbols[AUTOMATIC_SEMICOLON] && newline_count > 0) {
    // AUTOMATIC_SEMICOLON should not be issued in the middle of expressions
    // Thus, we exit this branch when encountering comments, else/catch clauses, etc.

    lexer->mark_end(lexer);
    lexer->result_symbol = AUTOMATIC_SEMICOLON;
    // The next statement starts on this line. Kept only if the semicolon
    // is: tree-sitter restores the state when the scan returns false.
    int16_t statement_indent = scanner->statement_indent;
    scanner->statement_indent = line_indent;

    // A `{` on the next line, deeper than the statement, continues it as
    // a block argument, as in `f(a)` + `  { b => c }`. scalac reads it so
    // in Scala 3, which inserts no line break before a line deeper than
    // the region, and in Scala 2, which accepts a `{` after one line break
    // wherever it can continue the expression. POSTFIX_OP is offered only
    // where an operand just ended, which an import or a declaration isn't.
    bool deeper_operand_line =
        newline_count == 1 && line_indent > statement_indent &&
        valid_symbols[POSTFIX_OP] && !valid_symbols[ERROR_SENTINEL];
    if (lexer->lookahead == '{' && deeper_operand_line) {
      return false;
    }

    // Scala 3 continues a `(` or `[` line the same way (isContinuing). Braces
    // push no region, so statement_indent can be stale there, and it is
    // trusted only at the width of an indented block. In a condition the
    // line has to reach its end, as in `if xs.exists` + `  (p) then`. The
    // line scan moves the lexer, but such a line keeps the semicolon below
    // anyway.
    if ((lexer->lookahead == '(' || lexer->lookahead == '[') &&
        deeper_operand_line) {
      if (valid_symbols[OUTDENT] && statement_indent == prev_width) {
        return false;
      }
      if (valid_symbols[CONTROL_TAIL_GATE]) {
        return !scan_rest_of_line(lexer).has_conditional_end;
      }
    }

    // Probably, a multi-line field expression, e.g.
    // a
    //  .b
    //  .c
    if (lexer->lookahead == '.') {
      return false;
    }

    // A statement never ends right before a closing bracket, and marker
    // slots would otherwise ask for a semicolon here.
    if (lexer->lookahead == ')' || lexer->lookahead == ']' ||
        lexer->lookahead == ',') {
      return false;
    }

    // Same, and it keeps a braced else-if chain from forking one marker
    // head per nested if. A `}` line that continues with more code
    // (`} | Mate`) keeps the semicolon and the old reading of its tail. A
    // trailing comment counts as the line end.
    if (lexer->lookahead == '}') {
      advance(lexer);
      for (;;) {
        advance_past_blanks(lexer);
        if (lexer->lookahead == '}' || lexer->lookahead == ')' ||
            lexer->lookahead == ']') {
          advance(lexer);
          continue;
        }
        if (lexer->lookahead == '/') {
          advance(lexer);
          if (lexer->lookahead == '/') {
            return false;
          }
          if (lexer->lookahead == '*') {
            advance(lexer);
            consume_block_comment_body(lexer);
            continue;
          }
        }
        break;
      }
      if (lexer->lookahead == '\n' || lexer->lookahead == '\r' ||
          lexer->eof(lexer)) {
        return false;
      }
      return true;
    }

    // Single-line and multi-line comments
    if (lexer->lookahead == '/') {
      advance(lexer);
      if (lexer->lookahead == '/') {
        return false;
      }
      if (lexer->lookahead == '*' && valid_symbols[BLOCK_COMMENT]) {
        advance(lexer);
        // The suppression rules must also see code after the comment
        // (`/* c */ else 2` must not be split). Lex the comment and carry
        // the pending newline to the next scan through the recovery above.
        consume_block_comment_body(lexer);
        advance_past_blanks(lexer);
        if (!(lexer->lookahead == '\n' || lexer->lookahead == '\r' ||
              lexer->eof(lexer))) {
          scanner->last_newline_count = newline_count;
          scanner->last_column = (int16_t)lexer->get_column(lexer);
          scanner->last_char = (int16_t)(lexer->lookahead & 0x7FFF);
        }
        return finish_block_comment(lexer);
      }
      // A lone '/' falls through with the lexer advanced past it, matching
      // the old flow.
    }

    // A blank line still separates the statements, here and in the word
    // branch below.
    if (is_op_char(lexer->lookahead)) {
      char op[4] = {0};
      int len = read_op_chars(lexer, op);
      // No statement break before a symbolic keyword, which cannot start a
      // statement. `@` is the one that can, since it opens an annotation.
      if (is_symbolic_keyword(op, len)) {
        return len == 1 && op[0] == '@';
      }
      if (newline_count == 1 &&
          (lexer->lookahead == '\n' || lexer->lookahead == '\r'
               ? operand_on_next_line(lexer, (uint32_t)indentation_size)
               : operand_follows(lexer))) {
        return false;
      }
      return true;
    }
    if (lexer->lookahead == '`') {
      if (newline_count == 1 && is_leading_infix_continuation(lexer, NULL)) {
        return false;
      }
      return true;
    }

    // A keyword that continues the enclosing expression suppresses the
    // semicolon, even when several are valid at once. Names and keywords
    // start alike, so the word is read once here and matched whole.
    if (is_word_start(lexer->lookahead)) {
      char word[sizeof "finally"];
      bool underscore_tail = false;
      int len = read_word(lexer, word, (int)sizeof word, &underscore_tail);
      // A name whose last characters are operator ones is an operator too,
      // so a line starting with it continues the line above. See isOperator
      // in the reference scanner.
      if (underscore_tail && is_op_char(lexer->lookahead)) {
        while (is_op_char(lexer->lookahead)) {
          advance(lexer);
        }
        if (newline_count == 1 && operand_follows(lexer)) {
          return false;
        }
        return true;
      }
      if (len <= 0) {
        return true;
      }
      // The first three also open a control tail, whose gate is zero width
      // since mark_end ran above.
      static const struct {
        const char *word;
        TSSymbol symbol;
        bool gated;
      } continuing_words[] = {
        {"else", ELSE, true},
        {"catch", CATCH, true},
        {"finally", FINALLY, true},
        {"extends", EXTENDS, false},
        {"with", WITH, false},
        {"derives", DERIVES, false},
        {"uses", USES, false},
      };
      for (unsigned i = 0;
           i < sizeof(continuing_words) / sizeof(continuing_words[0]); i++) {
        bool gate =
            continuing_words[i].gated && valid_symbols[CONTROL_TAIL_GATE];
        // Validity first: it rules out most words without the comparison.
        if ((!gate && !valid_symbols[continuing_words[i].symbol]) ||
            strcmp(word, continuing_words[i].word) != 0) {
          continue;
        }
        if (gate) {
          lexer->result_symbol = CONTROL_TAIL_GATE;
          return true;
        }
        return false;
      }
      // A case clause line needs no separator, and suppressing it keeps
      // a long else-if chain from forking one marker head per nested if
      // right before it. A case definition keeps its separator, and so
      // does a clause line that closes an enclosing bracket, whose
      // separator belongs to the surrounding expression.
      if (strcmp(word, "case") == 0 && !is_case_definition_word(lexer)) {
        LineScan line = scan_rest_of_line(lexer);
        if (line.has_case_arrow && !line.closes_bracket) {
          return false;
        }
        return true;
      }
      // `match` is a reserved word that never starts a statement, so it
      // always continues the previous expression.
      if (strcmp(word, "match") == 0) {
        return false;
      }
    }

    return true;
  }

  // An else/catch/finally that is not directly shiftable must first close the
  // open indented region (a dedented `else` after a braceless match closes it),
  // and `erased` is the modifier when a name follows. Both read the word, so it
  // is read once here. Skipped during error recovery, where every symbol looks
  // valid.
  static const char *const block_closing_words[] = {"else", "catch", "finally"};
  bool outdent_arm =
      valid_symbols[OUTDENT] &&
      !valid_symbols[CONTROL_TAIL_GATE] &&
      newline_count == 0 &&
      prev != -1 &&
      (
        (lexer->lookahead == 'e' && !valid_symbols[ELSE]) ||
        (lexer->lookahead == 'c' && !valid_symbols[CATCH]) ||
        (lexer->lookahead == 'f' && !valid_symbols[FINALLY])
      );
  // These are names too, and an alternative for each in every name position
  // cost the parse tables about 150KB per word. Lexing them here means the
  // parser only sees one where a modifier can stand.
  static const struct {
    char first;
    const char *word;
    TSSymbol symbol;
  } soft_modifiers[] = {
    {'e', "erased", ERASED_MODIFIER},
    {'o', "open", OPEN_MODIFIER},
    {'o', "opaque", OPAQUE_MODIFIER},
    {'i', "infix", INFIX_MODIFIER},
    {'t', "tracked", TRACKED_MODIFIER},
    {'t', "transparent", TRANSPARENT_MODIFIER},
    {'i', "inline", INLINE_MODIFIER},
    {'i', "into", INTO_MODIFIER},
    {'u', "update", UPDATE_MODIFIER},
    {'c', "consume", CONSUME_MODIFIER},
  };
  const unsigned soft_modifier_count =
      sizeof(soft_modifiers) / sizeof(soft_modifiers[0]);
  // Character first: it rules out most positions without the array load.
  bool modifier_arm = false;
  for (unsigned i = 0; i < soft_modifier_count; i++) {
    if (lexer->lookahead == soft_modifiers[i].first &&
        valid_symbols[soft_modifiers[i].symbol]) {
      modifier_arm = true;
      break;
    }
  }
  // The reader below cannot rewind, so `case` compares there rather than
  // scanning on its own and eating the start of another word.
  bool case_definition_arm =
      valid_symbols[CASE_DEFINITION_KEYWORD] && lexer->lookahead == 'c';
  if (!valid_symbols[ERROR_SENTINEL] &&
      (outdent_arm || modifier_arm || case_definition_arm)) {
    if (outdent_arm) {
      // OUTDENT is zero-width at the word, and the lexer cannot rewind once
      // read_word has consumed it.
      lexer->mark_end(lexer);
    }
    // Sized for the longest word above.
    char word[sizeof "transparent"];
    int len = read_word(lexer, word, (int)sizeof word, NULL);
    // read_word returns -1 when the word overflows the buffer, which would
    // otherwise leave a truncated prefix to compare against.
    if (len > 0) {
      if (case_definition_arm && strcmp(word, "case") == 0) {
        lexer->mark_end(lexer);
        if (is_case_definition_word(lexer)) {
          lexer->result_symbol = CASE_DEFINITION_KEYWORD;
          LOG("    CASE_DEFINITION_KEYWORD\n");
          return true;
        }
        return false;
      }
      TSSymbol modifier = 0;
      for (unsigned i = 0; i < soft_modifier_count; i++) {
        if (valid_symbols[soft_modifiers[i].symbol] &&
            strcmp(word, soft_modifiers[i].word) == 0) {
          modifier = soft_modifiers[i].symbol;
          break;
        }
      }
      if (modifier != 0) {
        // The modifier spans the word, unlike the zero-width OUTDENT.
        lexer->mark_end(lexer);
        // A name follows a modifier, so `def open(p)` and `a.infix` keep
        // reading as plain identifiers.
        // A statement can start where an XML literal can and `open` can (a
        // parameter list admits neither, and a lambda binding takes `erased`
        // alone).
        bool statement_start =
            valid_symbols[XML_TAG_START] && valid_symbols[OPEN_MODIFIER];
        bool follows = modifier == INLINE_MODIFIER
                           ? inline_modifier_follows(lexer)
                       : statement_start ? definition_follows_modifier(lexer)
                                         : modifier_name_follows(lexer);
        if (follows) {
          lexer->result_symbol = modifier;
          return true;
        }
        return false;
      }
      if (outdent_arm &&
          word_in(word, block_closing_words,
                  sizeof(block_closing_words) / sizeof(block_closing_words[0]))) {
        if (scanner->indents.size > 0) {
          array_pop(&scanner->indents);
        }
        LOG("    pop\n");
        LOG("    OUTDENT (mid-line closing keyword)\n");
        lexer->result_symbol = OUTDENT;
        return true;
      }
    }
    // The lexer has advanced past the word; nothing else can match it.
    return false;
  }

  while (is_space(lexer->lookahead)) {
    if (lexer->lookahead == '\n') {
      newline_count++;
    }
    skip(lexer);
  }

  // XML mode (SLS §10) starts only where the grammar makes XML_TAG_START
  // valid and the `<` is immediately followed by a name-start character, so
  // `< b` and `<-`, `<:`, `<=` fall through to the regular operator tokens.
  if (valid_symbols[XML_TAG_START] && !valid_symbols[ERROR_SENTINEL] &&
      lexer->lookahead == '<') {
    advance(lexer);
    if (is_xml_name_start(lexer->lookahead)) {
      lexer->mark_end(lexer);
      lexer->result_symbol = XML_TAG_START;
      return true;
    }
    return false;
  }

  // A floating point literal whose integer part uses digit separators.
  if (valid_symbols[FLOATING_POINT_WITH_SEPARATORS] &&
      !valid_symbols[ERROR_SENTINEL] && lexer->lookahead >= '0' &&
      lexer->lookahead <= '9') {
    return scan_float_with_separator(lexer);
  }

  // Right after `enum`, a symbolic word may be the definition's name. The
  // Scala 2 reading of `enum` as an identifier also admits an infix operator
  // there, which the internal lexer would pick. The name wins only when an
  // enum header follows it (`enum =:=[A, B] {`); otherwise `enum + 1` stays
  // an infix expression. A `/` may open a comment, so names with one go to
  // the internal lexer. The gate also marks a case argument, where an indent
  // is valid, and none is after `enum`.
  if (valid_symbols[NAME_GATE] && valid_symbols[OP_NAME] &&
      !valid_symbols[INDENT] &&
      !valid_symbols[ERROR_SENTINEL] && is_op_char(lexer->lookahead) &&
      lexer->lookahead != '/') {
    char op[4] = {0};
    int op_len = 0;
    do {
      if (op_len < 3) {
        op[op_len] = (char)lexer->lookahead;
      }
      op_len++;
      advance(lexer);
    } while (is_op_char(lexer->lookahead) && lexer->lookahead != '/');
    if (lexer->lookahead == '/') {
      return false;
    }
    lexer->mark_end(lexer);
    // Reserved sequences are never names (`enum = 2`, `{ enum => 1 }`).
    static const char *const reserved[] = {
        "=", "#", "@", "=>", "<-", "<:", ">:", "<%", "?=>", "=>>", ":"};
    if (op_len <= 3 &&
        word_in(op, reserved, sizeof(reserved) / sizeof(reserved[0]))) {
      return false;
    }
    while (lexer->lookahead == ' ' || lexer->lookahead == '\t') {
      advance(lexer);
    }
    int32_t c = lexer->lookahead;
    bool header = c == '[' || c == '{' || c == ':' || c == '(' ||
                  c == '\n' || c == '\r' || lexer->eof(lexer);
    if (!header && c >= 'a' && c <= 'z') {
      static const char *const clause[] = {"extends", "derives"};
      char next[sizeof "extends"];
      int len = read_word(lexer, next, (int)sizeof next, NULL);
      header = len > 0 &&
               word_in(next, clause, sizeof(clause) / sizeof(clause[0]));
    }
    if (!header) {
      return false;
    }
    lexer->result_symbol = OP_NAME;
    return true;
  }

  // A symbolic operator in postfix position is lexed here, as is the
  // fewer-braces colon. An operator that continues its expression, on the
  // same line or over a line break, stays with the internal per-class
  // tokens: since the postfix reading only exists through this branch, the
  // internal tokens admit no statement split after `left op`.
  // COLON_EOL only ever lexes a lone `:`, so that leg needs a colon first.
  // The branch also carries every operator ending in `/`, which the internal
  // tokens cannot express, so an operator class alone opens it too.
  if (!valid_symbols[ERROR_SENTINEL] && is_op_char(lexer->lookahead) &&
      ((valid_symbols[COLON_EOL] && lexer->lookahead == ':') ||
       valid_symbols[POSTFIX_OP] || valid_symbols[POSTFIX_STAR] ||
       valid_symbols[op_left_class(lexer->lookahead)] ||
       valid_symbols[OP_NAME])) {
    // Collect the operator. Only the first 3 chars are kept, since anything
    // longer cannot be one of the reserved sequences checked below. The
    // entry condition already checked the first character.
    char op[4] = {0};
    int op_len = 0;
    do {
      if (op_len < 3) {
        op[op_len] = (char)lexer->lookahead;
      }
      op_len++;
      advance(lexer);
    } while (is_op_char(lexer->lookahead));
    lexer->mark_end(lexer);
    // A `/` next carries the operator on, so the colon is not a lone one.
    if (op_len == 1 && op[0] == ':' && lexer->lookahead != '/') {
      // A lone `:` ending its line is the fewer-braces colon (scalac's
      // COLONeol), as is one before a lambda head that ends its line.
      // Deciding it at the token level kills the cross-newline
      // ascription fork that GLR would otherwise keep alive across the region.
      int16_t body_column = -1;
      if (valid_symbols[COLON_EOL] &&
          (rest_of_line_is_blank_or_comments(lexer) ||
           colon_lambda_follows(lexer, prev_width,
                                valid_symbols[AUTOMATIC_SEMICOLON] &&
                                    valid_symbols[POSTFIX_OP],
                                &body_column))) {
        scanner->lambda_column = body_column;
        lexer->result_symbol = COLON_EOL;
        return true;
      }
      return false;
    }
    // An operator may end in `/` when that `/` does not open a comment. A
    // regex cannot see the character after it, so this is the only reading,
    // and the first character alone fixes the SLS 6.12.3 precedence class.
    // `#!` opens a script header, whose path is not part of an operator.
    bool shebang = op_len >= 2 && op[0] == '#' && op[1] == '!';
    enum TokenType op_class = op_left_class(op[0]);
    if (lexer->lookahead == '/' && !shebang &&
        (valid_symbols[op_class] || valid_symbols[OP_NAME])) {
      // One step per OP_STEP in grammar.js. A `/` is taken only when what
      // follows it cannot open a comment, so the token never needs to give
      // characters back and the end is marked once, on the way out.
      bool ends_in_slash = false;
      bool at_comment = false;
      while (!at_comment) {
        int32_t c = lexer->lookahead;
        if (c == '/') {
          advance(lexer);
          at_comment = lexer->lookahead == '/' || lexer->lookahead == '*';
        } else if (is_op_char(c)) {
          advance(lexer);
        } else {
          break;
        }
        ends_in_slash = !at_comment && c == '/';
      }
      // A Unicode opchar would carry the operator past what this reads, so
      // hand the whole token back to the internal lexer.
      if (ends_in_slash && lexer->lookahead < 0x80) {
        lexer->mark_end(lexer);
        lexer->result_symbol = valid_symbols[op_class] ? op_class : OP_NAME;
        return true;
      }
      return false;
    }
    // The branch is also entered for COLON_EOL-only states. Everything from
    // here on emits a postfix token, so bail out early where none is valid.
    enum TokenType postfix_sym =
        (op_len == 1 && op[0] == '*') ? POSTFIX_STAR : POSTFIX_OP;
    if (!valid_symbols[postfix_sym]) {
      return false;
    }
    // These sequences are not infix operators, so the line does not
    // continue. They mirror the grammar's reserved string tokens. Entries
    // must stay at most 3 characters, or op[] above must grow. The
    // first-character gate skips the scan for the common operators.
    if (op[0] == '=' || op[0] == '<' || op[0] == '>' || op[0] == '#' ||
        op[0] == '@' || op[0] == '?') {
      static const char *const reserved[] = {
          "=", "#", "@", "=>", "<-", "<:", ">:", "<%", "?=>", "=>>"};
      if (op_len <= 3 &&
          word_in(op, reserved, sizeof(reserved) / sizeof(reserved[0]))) {
        return false;
      }
    }
    // A trailing comment counts as the line end because scalac treats it as
    // transparent, so `p || // c` still continues on the next line.
    if (!rest_of_line_is_blank_or_comments(lexer)) {
      // Mid-line, the call left the lookahead at the next real character (or
      // just past a lone `/`). An operator directly before a closing
      // delimiter or a list separator is postfix: the vararg splice `f(xs*)`
      // or `(p | q.r +) ^^ t`. The external token makes the whole
      // lower-precedence chain reduce first, which the per-class infix
      // tokens would not allow.
      if (is_close_or_separator(lexer->lookahead)) {
        lexer->result_symbol = postfix_sym;
        return true;
      }
      // The assignment `=` starts no expression either, so the operator is
      // the postfix one an update calls (`v<1> = 10`). The end is marked,
      // so reading past it to rule out `=>` and `==` is free.
      if (lexer->lookahead == '=') {
        advance(lexer);
        if (!is_op_char(lexer->lookahead)) {
          lexer->result_symbol = postfix_sym;
          return true;
        }
      }
      return false;
    }
    // The right operand must be able to start an expression. Comments and line
    // breaks before it are transparent. A comment-only tail to EOF is postfix.
    if (!has_operand(lexer)) {
      lexer->result_symbol = postfix_sym;
      return true;
    }
    // A `.` or a `=` next also ends the infix reading, but those lines read
    // best with the internal tokens, as before.
    if (lexer->lookahead == '.' || lexer->lookahead == '=') {
      return false;
    }
    // No expression starts with `@` either. The next line is an annotated
    // definition, so the operator was postfix (`x --?` + `@deprecated val
    // y = 1`).
    if (lexer->lookahead == '@') {
      lexer->result_symbol = postfix_sym;
      return true;
    }
    // A next line starting with a definition or modifier keyword begins a new
    // statement, so the operator was postfix (`x --?` + `val y = ...`, Scala 2
    // postfixOps).
    if (lexer->lookahead >= 'a' && lexer->lookahead <= 'z') {
      // Hard keywords that can only begin a definition. Soft modifiers
      // (`inline`, `open`, `opaque`, `transparent`, `infix`) stay out: they
      // are ordinary identifiers, so such a line can be the right operand.
      static const char *const definition_words[] = {
          "abstract", "class", "def",    "enum",      "export", "final",
          "given",    "import", "implicit", "lazy",   "object", "override",
          "package",  "private", "protected", "sealed", "trait", "type",
          "val",      "var",
      };
      // Sized for the longest word above. read_word reports a longer or
      // non-ASCII identifier as -1, which correctly skips the check.
      char word[sizeof "protected"];
      int len = read_word(lexer, word, (int)sizeof word, NULL);
      if (len > 0 &&
          word_in(word, definition_words,
                  sizeof(definition_words) / sizeof(definition_words[0]))) {
        lexer->result_symbol = postfix_sym;
        return true;
      }
    }
    // Any other operand continues the expression, on this line or over the
    // break; the internal per-class token carries the operator's precedence.
    return false;
  }

  // Mid-line block comments with no layout decision pending. `/*` is plain
  // text where SUPPRESS_BLOCK_COMMENT or a string-content state is valid.
  // In error recovery all symbols look valid and lexing the comment is safe.
  if (valid_symbols[BLOCK_COMMENT] && lexer->lookahead == '/' &&
      (valid_symbols[ERROR_SENTINEL] ||
       !(valid_symbols[SUPPRESS_BLOCK_COMMENT] ||
         valid_symbols[SIMPLE_STRING_MIDDLE] ||
         valid_symbols[INTERPOLATED_STRING_MIDDLE] ||
         valid_symbols[RAW_STRING_MIDDLE] ||
         valid_symbols[RAW_STRING_MULTILINE_MIDDLE] ||
         valid_symbols[INTERPOLATED_MULTILINE_STRING_MIDDLE] ||
         valid_symbols[MULTILINE_STRING_END]))) {
    advance(lexer);
    if (lexer->lookahead == '*') {
      advance(lexer);
      return lex_block_comment(lexer);
    }
    // A lone '/' or a line comment. Nothing else external can match here.
    return false;
  }

  if (valid_symbols[SIMPLE_STRING_START] && lexer->lookahead == '"') {
    advance(lexer);
    lexer->mark_end(lexer);

    if (lexer->lookahead == '"') {
      advance(lexer);
      if (lexer->lookahead == '"') {
        advance(lexer);
        lexer->result_symbol = SIMPLE_MULTILINE_STRING_START;
        lexer->mark_end(lexer);
        return true;
      }
    }

    lexer->result_symbol = SIMPLE_STRING_START;
    return true;
  }

  // We need two tokens of lookahead to determine if we are parsing a raw string,
  // the `raw` and the `"`, which is why we need to do it in the external scanner.
  if (valid_symbols[RAW_STRING_START] && lexer->lookahead == 'r') {
    advance(lexer);
    if (lexer->lookahead == 'a') {
      advance(lexer);
      if (lexer->lookahead == 'w') {
        advance(lexer);
        if (lexer->lookahead == '"') {
          lexer->mark_end(lexer);
          lexer->result_symbol = RAW_STRING_START;
          return true;
        }
      }
    }
  }

  if (valid_symbols[SIMPLE_STRING_MIDDLE]) {
    return scan_string_content(lexer, false, STRING_MODE_SIMPLE);
  }

  if (valid_symbols[INTERPOLATED_STRING_MIDDLE]) {
    return scan_string_content(lexer, false, STRING_MODE_INTERPOLATED);
  }

  if (valid_symbols[RAW_STRING_MIDDLE]) {
    return scan_string_content(lexer, false, STRING_MODE_RAW);
  }

  if (valid_symbols[RAW_STRING_MULTILINE_MIDDLE]) {
    return scan_string_content(lexer, true, STRING_MODE_RAW);
  }

  if (valid_symbols[INTERPOLATED_MULTILINE_STRING_MIDDLE]) {
    return scan_string_content(lexer, true, STRING_MODE_INTERPOLATED);
  }

  // We still need to handle the simple multiline string case, but there is
  // no `MULTILINE_STRING_MIDDLE` token, and `MULTILINE_STRING_END` is used
  // by all three of simple raw, and interpolated multiline strings. So this
  // check needs to come after the `INTERPOLATED_MULTILINE_STRING_MIDDLE` and
  // `RAW_STRING_MULTILINE_MIDDLE` check, so that we can be sure we are in a
  // simple multiline string context.
  if (valid_symbols[MULTILINE_STRING_END]) {
    return scan_string_content(lexer, true, STRING_MODE_SIMPLE);
  }

  // Scala 3 lets a `match`/`catch`'s `case` clauses align with the enclosing
  // region instead of indenting deeper. Open a flagged region so the OUTDENT
  // logic above closes it on a same-width non-case line. Only states after
  // `match`/`catch` or a case `=>` reach here, so no new grammar production is
  // needed. Returning false is safe because lookahead 'c' lets no other external
  // token fire.
  if (valid_symbols[INDENT] && !valid_symbols[ERROR_SENTINEL] &&
      newline_count > 0 && lexer->lookahead == 'c' &&
      prev != -1 && indentation_size == prev_width) {
    lexer->mark_end(lexer);
    if (is_case_clause_intro(lexer)) {
      array_push(&scanner->indents,
                 (int16_t)(indentation_size | CASE_INDENT_FLAG));
      lexer->result_symbol = INDENT;
      LOG("    INDENT (same-width case region)\n");
      return true;
    }
    // The word was not `case`. A `catch` at this width belongs to an
    // enclosing try. The `case` probe above stopped at its `t`, so the
    // remainder is `tch` (zero width: mark_end ran above).
    if (valid_symbols[CONTROL_TAIL_GATE] && scan_word(lexer, "tch")) {
      lexer->result_symbol = CONTROL_TAIL_GATE;
      return true;
    }
    return false;
  }

  // Zero-width gate before a control-tail keyword (see _control_tail_gate in
  // the grammar). Tails on the same line, and tails the semicolon machinery
  // never sees (inside parentheses, or after an emitted semicolon slot),
  // arrive here.
  //
  // An alphanumeric operator that ends its line shares the word read: it
  // continues the expression when the next line starts an operand, as a
  // symbolic one does. scalac's infixOps skips one line break after any
  // operator name when the next token can start an operand
  // (newLineOptWhenFollowing). Only the infix production takes this token,
  // so `a getOrElse` + `b` stays one expression instead of a postfix call
  // and a new statement. Everything else declines, and the internal word
  // token reads the name as before.
  bool gate = valid_symbols[CONTROL_TAIL_GATE];
  // Emitting the token kills every GLR fork that reads the word as
  // something else, so it's only offered where no fork can:
  // - The name has blanks before it. In `!a`, the `a` is the operand of a
  //   prefix operator, though a fork may read `!` as the left operand.
  // - No operand can start here. In `if (c) foo`, a fork reads `foo` as
  //   the branch, which is right unless a `then` follows.
  // Right after `enum` the word is the definition's name (see NAME_GATE).
  bool word_op = valid_symbols[WORD_OPERATOR_EOL] && newline_count == 0 &&
                 indentation_size > 0 && !valid_symbols[SIMPLE_STRING_START] &&
                 !valid_symbols[NAME_GATE];
  if ((gate || word_op) && !valid_symbols[ERROR_SENTINEL] &&
      (is_word_start(lexer->lookahead) || lexer->lookahead == '`')) {
    lexer->mark_end(lexer);
    if (lexer->lookahead == '`') {
      if (!word_op) {
        return false;
      }
      advance(lexer);
      while (lexer->lookahead != '`') {
        if (lexer->eof(lexer) || lexer->lookahead == '\n' ||
            lexer->lookahead == '\r') {
          return false;
        }
        advance(lexer);
      }
      advance(lexer);
    } else {
      char word[sizeof "protected"];
      bool underscore_tail = false;
      int len = read_word(lexer, word, (int)sizeof word, &underscore_tail);
      // `do` and `while` stay ungated: they can start a statement, and
      // gate validity blends in from unrelated GLR forks.
      static const char *const tail_words[] = {
          "catch", "else", "finally", "then", "yield"};
      if (len > 0 && word_in(word, tail_words,
                             sizeof(tail_words) / sizeof(tail_words[0]))) {
        if (gate) {
          lexer->result_symbol = CONTROL_TAIL_GATE;
          return true;
        }
        return false;
      }
      if (!word_op) {
        return false;
      }
      // Keywords never name an operator. `derives` and `end` are soft, but
      // after an operand they only ever start a clause.
      static const char *const keywords[] = {
          "abstract", "case",     "catch",   "class",   "def",     "derives",
          "do",       "else",     "end",     "enum",    "export",  "extends",
          "false",    "final",    "finally", "for",     "forSome", "given",
          "if",       "implicit", "import",  "lazy",    "macro",   "match",
          "new",      "null",     "object",  "override", "package", "private",
          "protected", "return",  "sealed",  "super",   "then",    "this",
          "throw",    "trait",    "true",    "try",     "type",    "val",
          "var",      "while",    "with",    "yield",
      };
      // A lone `_` is a placeholder or an eta-expansion, not a name.
      if (len > 0 &&
          (word_in(word, keywords, sizeof(keywords) / sizeof(keywords[0])) ||
           strcmp(word, "_") == 0)) {
        return false;
      }
      // An operator suffix after a final `_` belongs to the name: `unary_!`.
      if (underscore_tail) {
        while (is_op_char(lexer->lookahead)) {
          advance(lexer);
        }
      }
      // A non-ASCII letter carries the name on past what read_word takes.
      if (lexer->lookahead > 127) {
        return false;
      }
    }
    lexer->mark_end(lexer);
    // Only a comment may follow on the line. A block comment running onto
    // the next line is left to the internal tokens.
    if (!rest_of_line_is_blank_or_comments(lexer) ||
        (lexer->lookahead != '\n' && lexer->lookahead != '\r')) {
      return false;
    }
    if (lexer->lookahead == '\r') {
      advance(lexer);
    }
    if (lexer->lookahead == '\n') {
      advance(lexer);
    }
    int16_t width = 0;
    while (lexer->lookahead == ' ' || lexer->lookahead == '\t') {
      advance(lexer);
      width++;
    }
    // A blank line ends the expression (scalac's NEWLINES), and so does a
    // line that closes the indentation region (scalac's OUTDENT).
    if (lexer->eof(lexer) || lexer->lookahead == '\n' ||
        lexer->lookahead == '\r' || width < prev_width) {
      return false;
    }
    if (!has_operand(lexer) || lexer->lookahead == '.' ||
        lexer->lookahead == '=' || lexer->lookahead == '@') {
      return false;
    }
    // Words that start a definition or a clause can't start an operand.
    if (lexer->lookahead >= 'a' && lexer->lookahead <= 'z') {
      static const char *const not_operand[] = {
          "abstract", "case",   "catch",    "class",     "def",     "derives",
          "do",       "else",   "end",      "enum",      "export",  "extends",
          "final",    "finally", "forSome", "given",     "implicit", "import",
          "lazy",     "match",  "object",   "override",  "package", "private",
          "protected", "sealed", "then",    "trait",     "type",    "val",
          "var",      "with",   "yield",
      };
      char next[sizeof "protected"];
      int len = read_word(lexer, next, (int)sizeof next, NULL);
      if (len > 0 &&
          word_in(next, not_operand,
                  sizeof(not_operand) / sizeof(not_operand[0]))) {
        return false;
      }
    }
    lexer->result_symbol = WORD_OPERATOR_EOL;
    LOG("    WORD_OPERATOR_EOL\n");
    return true;
  }

  // A case clause where an expression starts is a partial function (SIP-75),
  // as in `val f = case (a, b) => a`. It opens the region of a case after a
  // colon, which ends with the line. After `catch` the clause is already
  // part of the grammar, so no region opens after a control tail.
  if (valid_symbols[INDENT] && !valid_symbols[ERROR_SENTINEL] &&
      newline_count == 0 && lexer->lookahead == 'c' &&
      scanner->lambda_column != AFTER_CONTROL_TAIL) {
    lexer->mark_end(lexer);
    if (is_case_clause_intro(lexer)) {
      // `for case x <- xs` is a generator.
      LineScan line = scan_rest_of_line(lexer);
      if (line.has_case_arrow && !line.generator_first) {
        array_push(&scanner->indents,
                   (int16_t)((prev_width < 0 ? 0 : prev_width) |
                             LAMBDA_LINE_FLAG | CASE_INDENT_FLAG));
        lexer->result_symbol = INDENT;
        LOG("    INDENT (case expression)\n");
        return true;
      }
    }
  }

  return false;
}

//
