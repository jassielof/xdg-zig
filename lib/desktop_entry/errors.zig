//! Error types for the XDG desktop entry parser

/// Errors that can occur during parsing
pub const ParseError = error{
    /// The file is not valid UTF-8
    InvalidUtf8,

    /// The required [Desktop Entry] group was not the first group
    DesktopEntryNotFirst,

    /// A group header is malformed
    InvalidGroupHeader,

    /// A group name contains invalid characters
    InvalidGroupName,

    /// Multiple groups have the same name
    DuplicateGroup,

    /// An entry appears before any group header
    EntryBeforeGroup,

    /// A key name is empty
    EmptyKey,

    /// A key name contains invalid characters
    InvalidKeyName,

    /// A locale postfix is malformed
    InvalidLocale,

    /// A line cannot be parsed
    InvalidLine,

    /// The required [Desktop Entry] group is missing
    MissingDesktopEntryGroup,

    /// A required key (Name or Type) is missing from [Desktop Entry]
    MissingRequiredKey,

    /// The Type value is not one of Application, Link, or Directory
    InvalidTypeValue,

    /// Type=Application requires an Exec key
    MissingExecForApplication,

    /// Type=Link requires a URL key
    MissingUrlForLink,

    /// A standard key has an invalid value type
    InvalidValue,

    /// A key is not valid for the entry type
    InvalidKeyForType,

    /// A localized key has no unlocalized fallback
    MissingUnlocalizedKey,

    /// A desktop action declared in Actions has no matching group
    MissingActionGroup,

    /// A desktop action is missing one of its required keys
    MissingActionKey,

    /// An Exec command line is invalid
    InvalidExec,
};
