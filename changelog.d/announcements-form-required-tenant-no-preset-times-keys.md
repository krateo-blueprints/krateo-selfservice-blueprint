### Changed
- **The "New announcement" form no longer lets a notice go to the wrong tenant, and no longer presets a stale time.** With the scope "One tenant" the
  field "Tenant namespace" is required, is shown directly below Scope (not folded under "Advanced") and has no preset: the person has to pick the tenant
  (before, the first tenant of the list was preset and the field sat in the collapsed group). "Starts at" and "Ends at" are no longer preset: the preset
  was computed when snowplow cached the form's answer, so it could already be in the past; both descriptions now carry an example. Every visible text of the
  page, the table and both forms has a translation key (`app.announcements.*`, listed in `announcements/tests/translation-keys.txt`) beside its English
  literal; the menu entry and the header title carry theirs only while `portal.nav.label` is the default. The Withdraw confirmation still names the notice ("Withdraw ${name}?"): its key
  takes the row's name through `titleParams`. The severity labels are capitalised. The catalog texts (English, Italian) belong in the frontend catalog.
- **`announcements`: the frontend floor is 1.8.218** (`krateo.io/requires-frontend` and `requires-frontend-crd`, was 1.8.214): the Form `optionLabels` (Scope and Severity choice labels) is in the published frontend-crds chart from 1.8.218 (read from the published charts: present at 1.8.216 and from 1.8.218, absent at 1.8.217 and below 1.8.216). Below it the API server drops the field and the choices show their raw values.
