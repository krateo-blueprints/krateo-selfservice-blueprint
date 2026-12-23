### Changed
- **restore-check refuses time limits that do not fit the job.** The chart adds up the time limits of the switched-on sets (ready, read, restore and integrity, plus 600 s each) and refuses to render when they exceed `activeDeadlineSeconds`, with a sentence that says what to raise. The default of `activeDeadlineSeconds` is now 14400 (it was 10800): with the defaults the three sets can take 10740 s one after the other, and the old value left 60 s of room.
  **Before you upgrade:** if you set `activeDeadlineSeconds` yourself, it must be at least the sum the refusal names.
