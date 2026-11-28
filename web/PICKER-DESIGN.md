# Reusable Command-Palette Picker Design

Infinity uses a shared command-palette picker pattern (`web/index.html`) for compact popover selectors with instant fuzzy search, optional category/provider filtering, and full keyboard ergonomics. Reuse this layout and controller for any future picker (models, sessions, files, commands, tools, branches).

## Visual Anatomy

```text
┌──────────────────────────────────────────────────────────────────────┐
│ [ Primary Tabs ]                                      Active Summary │  .palette-head (.palette-tabs)
├──────────────────────────────────────────────────────────────────────┤
│  Subtab A   Subtab B   Subtab C                                      │  .palette-subtabs (optional)
├──────────────────────────────────────────────────────────────────────┤
│  🔍  Search…                                            ×   12 / 477 │  .palette-search
├──────────────────────────────────────────────────────────────────────┤
│  ✓  Primary Label                                    Right Metadata  │  .palette-list (.palette-option)
│     Secondary Label                                  Right Metadata  │
├──────────────────────────────────────────────────────────────────────┤
│  ↑ ↓ Navigate   ↵ Select   Esc Close                 Optional Legend │  .palette-foot
└──────────────────────────────────────────────────────────────────────┘
```

1. **Trigger pill (`.palette-picker > summary`)**: Rounded pill (`border-radius: 999px`) showing `Label · Active Value ⌄` with a custom rotating SVG chevron (no browser disclosure triangles).
2. **Elevated sheet (`.palette-sheet`)**: Positioned above or below its anchor (`border-radius: 1rem`), opaque theme-adaptive surface (`light-dark(#ffffff, #18191e)`), soft `15%` hairline border, multi-layer drop shadow, and a subtle `120ms` entrance animation (disabled under `prefers-reduced-motion`).
3. **Header & segmented tabs (`.palette-head`, `.palette-tabs`)**: Segmented control track (`7%` tint, `3px` padding) with an elevated active pill (`light-dark(#ffffff, #272932)`) on the left, and a right-aligned truncated active value summary.
4. **Provider / category subtabs (`.palette-subtabs`)**: Optional horizontal tab bar with active accent underline (`2px solid var(--accent)`) and an optional active-selection dot (`.has-active::after`), scoping search results to one source at a time.
5. **Command search bar (`.palette-search`)**: Flush bar separated by hairline borders, accent search icon, borderless input, conditional `×` clear button, and a tabular-nums `{matched} / {total}` pill badge.
6. **Ranked list (`.palette-list`, `.palette-option`)**: Fixed-height scrollable region (`height: min(22.5rem, 44dvh)`, `overscroll-behavior: contain`, thin scrollbar) so bottom-anchored sheets never jump vertically when switching provider tabs or narrowing search results. Fixed-item sub-views (like `.routing-list`) override to `height: auto`. Each row has:
   - Left (`.palette-option-main`): fixed `15px` SVG checkmark slot (`.palette-option-check`) + primary title (`.palette-option-title`, optionally splitting muted prefix + crisp name).
   - Right (`.palette-meta`): compact tabular-nums metadata (e.g., input/output cost per 1M tokens, tokens/sec, shortcut key, or timestamp). Avoid duplicating the primary label here.
   - **Selection vs Hover**: Keyboard selection uses `.is-selected` (`16%` accent tint + `34%` inset accent ring); pointer hover uses `:hover:not(.is-selected)` (`6%` neutral tint) so pointer motion never hijacks keyboard selection.
7. **Footer (`.palette-foot`)**: Hairline top border, muted `<kbd>` legend on the left (`↑ ↓ Navigate`, `↵ Select`, `Esc Close`), and an optional right-aligned unit legend (e.g., `in / out per 1M`).

## Interaction & Keyboard Contract

- **Instant typing**: Opening the picker (or clicking any role/provider tab) focuses the search input immediately.
- **Nitro-style fuzzy ranking (`fuzzyScore`)**:
  - Whitespace in the query is ignored (`gpt 5 m` matches `openai/gpt-5-mini` and `OpenAI: GPT-5 Mini`).
  - Rewards word/separator boundaries, camelCase transitions, consecutive runs, first character, exact case, and basename matches (after `/` or `: `).
  - Penalizes gaps and overall length so tighter, shorter matches win ties; equal scores keep source order.
- **Navigation**:
  - `ArrowDown` / `Ctrl+N` and `ArrowUp` / `Ctrl+P` move selection **clamped at both ends (no wrap)**, scrolling only `.palette-list.scrollTop` (never scrolling the outer page).
  - `PageDown` / `PageUp` jump by 12 rows.
  - `Enter` accepts the highlighted row, closes the sheet, and returns focus to the caller's target (e.g. `#prompt`).
  - `Escape` or clicking outside dismisses the sheet without changing the selection.

## Reusing `createFuzzyPalette` in `web/index.html`

```js
const palette = createFuzzyPalette({
  details: document.getElementById('my-picker'),
  searchInput: document.getElementById('my-search'),
  clearButton: document.getElementById('my-search-clear'),
  countElement: document.getElementById('my-count'),
  listElement: document.getElementById('my-listbox'),
  optionIdPrefix: 'my-option',
  getItems: () => items,
  getActiveKey: () => currentKey,
  getKey: (item) => item.id,
  scoreItem: (query, item) => fuzzyScore(query, item.label),
  renderOption: (li, item, isActive) => { /* populate .palette-option-main and .palette-meta */ },
  emptyText: () => 'No matches',
  onSelect: (item) => { /* apply selection */ },
  onOpen: () => { /* sync tabs/header before refilter */ },
  onClose: () => { /* optional cleanup */ },
  onAcceptFocus: () => input.focus(),
});
```
