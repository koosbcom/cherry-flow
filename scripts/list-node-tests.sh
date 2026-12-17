#!/usr/bin/env bash
# Lists the Node dispatcher's tests, one "file :: title" line per test, so the Swift port can count what is left.
# Usage: scripts/list-node-tests.sh <folder with *.test.mjs>. Reads the files only.
# Tests whose title starts with "PI-34" stay out of the port: their lines start with "# PI-34 :: ".
# A test made in a top-level `for (const [a, b] of [[…], …]) {` loop is listed once per case, its `${a}` filled in.
set -euo pipefail
dir="${1:?usage: list-node-tests.sh <folder with *.test.mjs>}"
[ -d "$dir" ] || { echo "No such folder: $dir" >&2; exit 2; }
shopt -s nullglob
files=("$dir"/*.test.mjs)
[ ${#files[@]} -gt 0 ] || { echo "No *.test.mjs in $dir" >&2; exit 2; }
for f in "${files[@]}"; do
  FILE="$(basename "$f")" perl -e '
    local $/; my $src = <>;
    my @lines = split /\n/, $src, -1;
    # Values of a JS array literal: a list of cases, each a list of string values (undef for anything else).
    sub cases {
      my ($t) = @_; my ($depth, $i, @out, $cur, $val, $str) = (0, 0);
      while ($i < length $t) {
        my $c = substr($t, $i, 1);
        if ($c eq "\"" || $c eq "\x27" || $c eq "`") {
          my $q = $c; my $s = ""; $i++;
          while ($i < length $t && substr($t, $i, 1) ne $q) { if (substr($t, $i, 1) eq "\\") { $i++ } $s .= substr($t, $i, 1); $i++ }
          $i++; $str = $s if $depth == 2; next;
        }
        if ($c eq "[" || $c eq "{" || $c eq "(") { $depth++; $cur = [] if $depth == 2 && $c eq "["; $str = undef if $depth == 2; }
        elsif ($c eq "]" || $c eq "}" || $c eq ")") {
          if ($depth == 2) { push @$cur, $str; push @out, $cur; $str = undef }
          $depth--; last if $depth == 0;
        }
        elsif ($c eq "," && $depth == 2) { push @$cur, $str; $str = undef }
        elsif ($c eq "," && $depth == 1) { }
        elsif ($depth == 2 && $c !~ /\s/) { $str = undef unless defined $str }
        $i++;
      }
      return @out;
    }
    my ($vars, @loop);
    for (my $n = 0; $n < @lines; $n++) {
      my $l = $lines[$n];
      if ($l =~ /^for \(const \[([\w\s,]+)\] of \[/) {
        $vars = [map { s/\s//gr } split /,/, $1];
        my $rest = join("\n", @lines[$n .. $#lines]); $rest =~ s/^.*? of //s;
        @loop = cases($rest);
        next;
      }
      if ($l =~ /^\}/) { $vars = undef; @loop = (); next }
      next unless $l =~ /^\s*test\(\s*("((?:[^"\\]|\\.)*)"|\x27((?:[^\x27\\]|\\.)*)\x27|`((?:[^`\\]|\\.)*)`)/;
      my $t = defined $2 ? $2 : defined $3 ? $3 : $4;
      $t =~ s/\\(.)/$1/g;
      my @titles = ($t);
      if (defined $4 && $vars && @loop && $t =~ /\$\{/) {
        @titles = ();
        for my $case (@loop) {
          my $x = $t;
          for my $k (0 .. $#$vars) { my $v = $case->[$k]; $x =~ s/\$\{\Q$vars->[$k]\E\}/$v/g if defined $v }
          push @titles, $x;
        }
      }
      print(($_ =~ /^PI-34\b/ ? "# PI-34 :: " : ""), "$ENV{FILE} :: $_\n") for @titles;
    }
  ' "$f"
done
