### Fixed
- **`status.runningImages` keeps its last value when the pods cannot be read**, and is then listed in `status.unrefreshedFields`. The field
  used to disappear instead.
