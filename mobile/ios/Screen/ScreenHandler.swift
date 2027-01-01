import AgoraReplayKitExtension

/// iOS gives the pictures of the whole screen only to an extension. Agora's handler passes them on to Astation, on this
/// phone, and Astation sends them over the discussion's connection.
final class ScreenHandler: AgoraReplayKitHandler {}
