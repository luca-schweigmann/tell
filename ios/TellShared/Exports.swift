// Shared dynamic runtime for TellIOS and TellKeyboard.
//
// FluidAudio, TellCore, TellMeetings and TellSync are shipped once in this
// framework instead of being statically linked into both the app executable
// and the keyboard extension. The framework is built with
// APPLICATION_EXTENSION_API_ONLY=YES and embedded only in Tell.app; the
// keyboard extension links it without embedding a second copy.
@_exported import FluidAudio
@_exported import TellCore
@_exported import TellMeetings
@_exported import TellSync
@_exported import TellMCP
