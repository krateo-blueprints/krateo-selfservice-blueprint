### Fixed
- **The gate check looks at a console approved under the name `keystone`**, the client id in the blueprint contract; it only knew `horizon`, which it still accepts for this
  version only. An approved console with any other name is reported as `unknownConsole` and counted in the run line (`consoleUnknown`), without an Alert.
