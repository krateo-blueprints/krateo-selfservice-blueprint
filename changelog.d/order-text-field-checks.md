### Changed
- **Text fields are checked before the platform is built.** A text field or a label of an order that holds a control character or an unusual line break is refused by the schema. The chart writes and reads YAML only through helpers that stop the render when a value cannot be written or read back, and it renders no virtual cluster settings that lack one of their main parts.
