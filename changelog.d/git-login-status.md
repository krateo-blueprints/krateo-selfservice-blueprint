### Added
- **A customer's status shows whether the platform's Git login is handed over, and if not, why.** New field `status.gitLogin`, one of four
  fixed texts. It stands as one annotation on the platform's portal route. When the text changes, the control plane is not replaced. The field needs the
  component entry of this release in the platform installer. See `docs/child-composition-status.md`.
- `hack/check-git-login.py` names the customers who would lose the Git login in the step to 0.2.177 or later. Run it before that step.
