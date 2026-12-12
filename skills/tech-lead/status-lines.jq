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

# A line outside a comment, with its complete comments removed: the text
# left, and whether a comment opens and stays open at its end.
def _strip_html:
  gsub("<!--.*?-->"; "") as $s
  | if ($s | test("<!--")) then {text: ($s | sub("<!--.*$"; "")), open: true}
    else {text: $s, open: false} end;

def _status_body_lines:
  gsub("\r"; "") | split("\n")
  | reduce .[] as $l ({in: false, fence: null, html: false, lines: []};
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
      elif ($l | test("^#{1,2}(\\s|$)")) then
        .in = ($l | test("^##\\s+Status\\s*$"; "i"))
      else
        ($l | _strip_html) as $r
        | .html = $r.open
        | if .in then .lines += [$r.text] else . end
      end)
  | .lines[];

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
  [(. // "") | _status_body_lines | _status_mark];
