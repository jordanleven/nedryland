# The review marks in a pull request body's `## Status` section.
#
# Use with `jq -L <this dir> 'include "status-lines"; ...'`. Shared by
# pr-status.sh and the review-marks workflow, so both read the lines the
# same way.
#
# status_marks, given the body as a string, gives an array of
# [kind, verdict, sha] in body order:
#   ["review", "approved" | "changes requested" | "blockers", sha]
#       from `- /code-review: <verdict> on <sha>` (the older
#       `- /code-review (agent <x>): ...` form too)
#   ["lead", "checked", sha]
#       from `- lead: fixes checked on <sha>`
#   ["jordan", "ok", sha]
#       from `- Jordan: OK on <sha> (Orca item <n>)`
#   ["unparsed", "", ""]
#       any other line starting `- /code-review`, `- lead:` or `- Jordan:`,
#       except `- /code-review: pending` (or `not yet run`)
# SHAs are 7 to 40 hex characters, lowercased. Verdicts and `lead:` match
# in any case and may end with a period; `Jordan: OK` is matched exactly.
#
# Only lines under a `## Status` heading count, up to the next `#` or `##`
# heading, and never inside fenced code or an HTML comment (where PR
# templates keep their instructions). A fence closes only on the same
# character, repeated at least as often as it opened.
#
# open_questions, given the body as a string, gives an array of the
# unticked questions under a `Needs your call` heading, read by the same
# rules: the text of each `- [ ] <question>` line (any list marker, at
# any depth, in a blockquote too, so a nested box counts). A ticked
# `- [x]` line, a plain sub-bullet and `None.` aren't open; a body
# without the section has none. So that a near miss can't hide a
# question, the heading may be at any level from 1 to 6 and have text
# after it (`## Needs your call (2)`); the section runs to the next `#`
# or `##` heading.
#
# has_needs_your_call, given the body as a string, is whether it has
# that heading outside code fences and HTML comments.
#
# The review-marks workflow skips a body edit when neither body holds any
# of the phrases read here (`approved on `, `[ ]` and so on). A new mark or
# box format needs adding to its `relevant` input too.
#
# An inline code span is literal, so a `<!--` inside one doesn't open a
# comment.

# A line outside a comment, with its complete comments removed: the text
# left, and whether a comment opens and stays open at its end.
def _strip_html:
  gsub("(?<c>`+[^`]*?`+)"; .c | gsub("<!--"; "\u0001"))
  | gsub("<!--.*?-->"; "") as $s
  | if ($s | test("<!--")) then {text: ($s | sub("<!--.*$"; "")), open: true}
    else {text: $s, open: false} end
  | .text |= gsub("\u0001"; "<!--");

# The heading lines that open a section, as regexes, matched in any case.
def _status_heading: "^##\\s+Status\\s*$";
def _needs_heading: "^#{1,6}\\s+Needs your call\\b";

# A section's state: the lines under a heading matching $start, as above,
# and whether such a heading was seen.
def _section($start):
  gsub("\r"; "") | split("\n")
  | reduce .[] as $l ({in: false, seen: false, fence: null, html: false, lines: []};
      if .fence != null then
        (($l | capture("^ {0,3}(?<f>`+|~+)\\s*$") | .f) // "") as $f
        | .fence as $open
        | if ($f | startswith($open.c)) and ($f | length) >= $open.n
          then .fence = null else . end
      elif .html then
        if ($l | test("-->")) then
          # What follows the close may hold more comments, or open one.
          ($l | sub("^.*?-->"; "") | _strip_html) as $r
          | .html = $r.open
          | if .in then .lines += [$r.text] else . end
        else . end
      elif ($l | test("^ {0,3}(```|~~~)")) then
        ($l | capture("^ {0,3}(?<f>`+|~+)") | .f) as $f
        | .fence = {c: $f[0:1], n: ($f | length)}
      elif ($l | test($start; "i")) then
        .in = true | .seen = true
      elif ($l | test("^#{1,2}(\\s|$)")) then
        .in = false
      else
        ($l | _strip_html) as $r
        | .html = $r.open
        | if .in then .lines += [$r.text] else . end
      end);

def _section_lines($start): _section($start) | .lines[];

def _status_mark:
  (capture("^\\s*[-*+]\\s*/code-review( \\(agent [^)]+\\))?: (?<v>approved|changes requested|blockers) on (?<sha>[0-9a-fA-F]{7,40})\\.?\\s*$"; "i")
    | ["review", (.v | ascii_downcase), (.sha | ascii_downcase)])
  // (capture("^\\s*[-*+]\\s*lead: fixes checked on (?<sha>[0-9a-fA-F]{7,40})\\.?\\s*$"; "i")
    | ["lead", "checked", (.sha | ascii_downcase)])
  // (capture("^\\s*[-*+]\\s*Jordan: OK on (?<sha>[0-9a-fA-F]{7,40}) \\(Orca item [^)]+\\)\\.?\\s*$")
    | ["jordan", "ok", (.sha | ascii_downcase)])
  // (if test("^\\s*[-*+]\\s*/code-review( \\(agent [^)]+\\))?: (pending|not yet run)\\.?\\s*$"; "i") then empty
     elif test("^\\s*[-*+]\\s*(/code-review\\b|lead:|Jordan:)"; "i") then ["unparsed", "", ""]
     else empty end);

def status_marks:
  [(. // "") | _section_lines(_status_heading) | _status_mark];

def open_questions:
  [(. // "") | _section_lines(_needs_heading)
   | capture("^\\s*(?:>\\s*)*(?:[-*+]|[0-9]+[.)])\\s+\\[ \\]\\s*(?<q>.*?)\\s*$") | .q
   | if . == "" then "(blank question)" else . end];

def has_needs_your_call:
  (. // "") | _section(_needs_heading) | .seen;
