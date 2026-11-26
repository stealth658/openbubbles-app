import 'package:bluebubbles/database/models.dart';

/// Encapsulates all data required to perform a single send operation.
///
/// Passed from the text field / recorder through [ConversationViewController]
/// to [SendAnimation], replacing the previous ad-hoc Tuple6 + isAudioMessage pair.
class SendData {
  const SendData({
    required this.attachments,
    required this.text,
    required this.subject,
    this.replyGuid,
    this.replyPart,
    this.effectId,
    this.isAudioMessage = false,
    this.attributedBody,
  });

  final List<PlatformFile> attachments;
  final String text;
  final String subject;
  final String? replyGuid;
  final int? replyPart;
  final String? effectId;

  /// Whether the attached file is a voice/audio recording.
  final bool isAudioMessage;

  /// Mentions and formatting typed in the composer, with [text] already
  /// expanded (a mention sits in the field as a one-character placeholder).
  /// Null when the text is plain.
  final AttributedBody? attributedBody;
}
