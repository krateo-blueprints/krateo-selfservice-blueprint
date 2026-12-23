### Changed
- **The record guard's planted-defect checks run in five parallel jobs.** The single check took almost two hours, close to its limit; each of the five now takes about a fifth of that, every defect runs in exactly one job, and a job fails if the defects it reached are not all the ones the script declares.
