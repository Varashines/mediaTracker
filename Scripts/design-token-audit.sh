#!/usr/bin/env bash
# Design-token audit.
#
# Counts raw numeric paddings, corner radii and font sizes that bypass AppTheme,
# against a budget that may only go down. Run locally or in CI.
#
# The budget is deliberately a single number rather than a per-file allowance:
# the goal is fewer ad-hoc values overall, and a file-by-file budget starts
# arguments about which file "deserves" more.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$ROOT/Sources/MediaTracker"
BUDGET_FILE="$ROOT/Scripts/design-token-budget.txt"

# AppTheme defines the tokens; it is the one place raw values belong.
# These surfaces render to an image (or preview one) at a fixed scale. Their
# typography is part of the artwork rather than the app chrome, so it is
# intentionally outside this budget.
EXCLUDES=(
  --exclude='MediaShareCardView.swift'
  --exclude='EpisodeShareCardView.swift'
  --exclude='YearReviewShareCardView.swift'
  --exclude='PassportCardView.swift'
  --exclude='SharePreviewPopup.swift'
  --exclude='EpisodeSharePopup.swift'
  --exclude='YearReviewSharePopup.swift'
  --exclude='CustomShareMenuView.swift'
)

count_pattern() {
  (grep -rEho "$1" "$SRC" --include='*.swift' --exclude='AppTheme.swift' "${EXCLUDES[@]}" || true) | wc -l | tr -d ' '
}

padding=$(count_pattern '\.padding\([^)]*[0-9][^)]*\)')
radius=$(count_pattern 'cornerRadius: *[0-9.]+')
font=$(count_pattern '\.system\(size: *[0-9.]+')
total=$((padding + radius + font))

budget=0
if [ -f "$BUDGET_FILE" ]; then
  budget=$(tr -d '[:space:]' < "$BUDGET_FILE")
fi

printf 'Design token audit\n'
printf '  raw paddings:   %s\n' "$padding"
printf '  raw radii:      %s\n' "$radius"
printf '  raw font sizes: %s\n' "$font"
printf '  total:          %s (budget %s)\n' "$total" "$budget"

echo
echo 'Files with the most raw font sizes:'
grep -rEc '\.system\(size: *[0-9.]+' "$SRC" --include='*.swift' --exclude='AppTheme.swift' "${EXCLUDES[@]}" \
  | awk -F: '{ print $2 "\t" $1 }' | sort -rn | head -8 \
  | while IFS=$'\t' read -r count file; do
      printf '  %4s  %s\n' "$count" "${file#"$ROOT"/}"
    done

echo
echo 'Spacing token usage:'
for token in micro mini tiny compact small smallMedium medium large xLarge section pageMargin grid sectionGap cardGap; do
  uses=$( (grep -rho "Spacing\.$token\b" "$SRC" --include='*.swift' || true) | wc -l | tr -d ' ')
  printf '  Spacing.%-12s %s\n' "$token" "$uses"
done

echo
echo 'Radius token usage:'
for token in micro small appleTV medium large xl card; do
  uses=$( (grep -rho "Radius\.$token\b" "$SRC" --include='*.swift' || true) | wc -l | tr -d ' ')
  printf '  Radius.%-13s %s\n' "$token" "$uses"
done

if [ "$total" -gt "$budget" ]; then
  echo
  echo "❌ Design token budget exceeded: $total > $budget."
  echo "   Use AppTheme.Spacing / Radius / Font tokens instead of raw values."
  exit 1
fi

echo
echo "✅ Within budget: $total / $budget raw values"
