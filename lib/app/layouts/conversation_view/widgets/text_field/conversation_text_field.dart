import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/composer_suggestions.dart';
import 'dart:async';
import 'dart:math';

import 'package:audio_waveforms/audio_waveforms.dart';
import 'package:bluebubbles/app/components/custom_text_editing_controllers.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/media_picker/text_field_attachment_picker.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/send_animation.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/conversation_text_field_local_controller.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/helpers/text_field_match_helper.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/text_field_component.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/text_field_emoji_picker_section.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/text_field_icon_bar.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/text_field_recording_overlay.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/text_field_suffix.dart';
import 'package:bluebubbles/app/wrappers/stateful_boilerplate.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/main.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/services/ui/chat/send_data.dart';
import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path/path.dart' hide context;
import 'package:permission_handler/permission_handler.dart';
import 'package:universal_io/io.dart';

export 'text_field_component.dart' show TextFieldComponent, TextFieldComponentState;

class ConversationTextField extends CustomStateful<ConversationViewController> {
  const ConversationTextField({
    super.key,
    required super.parentController,
  });

  static ConversationTextFieldState? of(BuildContext context) {
    return context.findAncestorStateOfType<ConversationTextFieldState>();
  }

  @override
  ConversationTextFieldState createState() => ConversationTextFieldState();
}

class ConversationTextFieldState extends CustomState<ConversationTextField, void, ConversationViewController>
    with TickerProviderStateMixin {
  final recorderController = kIsWeb ? null : RecorderController();
  final localController = ConversationTextFieldLocalController();
  final _emojiScrollController = ScrollController();

  Chat get chat => controller.chat;

  String get chatGuid => chat.guid;

  bool get showAttachmentPicker => controller.showAttachmentPicker.value;

  late final double emojiPickerHeight = max(256, context.height * 0.4);
  late final emojiColumns =
      NavigationSvc.width(context) ~/ 56; // Intentionally not responsive to prevent rebuilds when resizing
  RxBool get showEmojiPicker => controller.showEmojiPicker;

  final proxyController = TextEditingController();

  @override
  void initState() {
    super.initState();
    forceDelete = false;

    // Load the initial chat drafts
    getDrafts();

    controller.textController.processMentions();

    // Save state
    localController.oldTextFieldSelection.value = controller.textController.selection;

    if (controller.fromChatCreator) {
      controller.focusNode.requestFocus();
    } else if (SettingsSvc.settings.autoOpenKeyboard.value && !controller.fromSearchResult) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        controller.focusNode.requestFocus();
      });
    }

    controller.focusNode.addListener(_onFocusChange);
    controller.subjectFocusNode.addListener(_onSubjectFocusChange);

    controller.textController.addListener(_onTextChange);
    controller.subjectTextController.addListener(_onSubjectTextChange);

    {
      proxyController.addListener(() {
        if (proxyController.text.isEmpty) return;
        String emoji = proxyController.text;
        proxyController.clear();
        TextEditingController realController =
            controller.editing.lastOrNull?.controller ?? controller.lastFocusedTextController;
        String text = realController.text;
        TextSelection selection = realController.selection;
        // The field may never have had a cursor (panel opened first): append.
        if (!selection.isValid || selection.end > text.length) {
          selection = TextSelection.collapsed(offset: text.length);
        }

        realController.text = text.substring(0, selection.start) + emoji + text.substring(selection.end);
        realController.selection = TextSelection.collapsed(offset: selection.start + emoji.length);

        // On phones the panel stands in for the keyboard, so don't refocus
        // (that would bring the keyboard back up after every emoji).
        if (kIsDesktop || kIsWeb) {
          (controller.editing.lastOrNull?.controller.focusNode ?? controller.lastFocusedNode).requestFocus();
        }
      });
    }
  }

  void getDrafts() async {
    getTextDraft();
    await getAttachmentDrafts();
  }

  void getTextDraft({String? text}) {
    // Skip restoring a draft when navigating from the chat creator — the send path
    // clears both the text controller and the persisted draft before navigating, so
    // any non-empty value here would be a stale artifact on the CVC's chat object.
    if (controller.fromChatCreator) return;
    // Read from ChatState — it is the source of truth and is always up-to-date,
    // even before the async DB write from a previous session has completed.
    final incomingText = text ?? ChatsSvc.getChatState(chatGuid)?.textFieldText.value ?? chat.textFieldText;
    if (incomingText != null && incomingText.isNotEmpty && incomingText != controller.textController.text) {
      controller.textController.text = incomingText;
    }
  }

  Future<void> getAttachmentDrafts({List<String> attachments = const []}) async {
    // Read from ChatState — it is the source of truth and is always up-to-date.
    // Fall back to chat.textFieldAttachments for the first load after a cold start
    // (before ChatState has been updated by any setChatTextFieldAttachments call).
    final incomingAttachments = attachments.isNotEmpty
        ? attachments
        : (ChatsSvc.getChatState(chatGuid)?.textFieldAttachments.toList() ?? chat.textFieldAttachments);
    final currentPicked = controller.pickedAttachments.map((element) => element.path).toList();
    if (incomingAttachments.any((element) => !currentPicked.contains(element))) {
      controller.pickedAttachments.clear();
    }

    for (String s in incomingAttachments) {
      final file = File(s);
      if (!currentPicked.contains(s) && await file.exists()) {
        final bytes = await file.readAsBytes();
        controller.pickedAttachments.add(PlatformFile(
          name: basename(file.path),
          bytes: bytes,
          size: bytes.length,
          path: s,
        ));
      }
    }
  }

  // Named methods rather than inline closures so dispose() can remove them: tear-offs of the same method on the
  // same object compare ==, which is how removeListener matches. The focus nodes and text controllers belong to
  // the ConversationViewController, which can outlive this widget and hand them to the next one.
  void _onFocusChange() => focusListener(false);
  void _onSubjectFocusChange() => focusListener(true);
  void _onTextChange() => textListener(false);
  void _onSubjectTextChange() => textListener(true);

  void focusListener(bool subject) async {
    final _focusNode = subject ? controller.subjectFocusNode : controller.focusNode;
    // OPTIMIZATION: Only update if state actually needs to change
    if (_focusNode.hasFocus && controller.showAttachmentPicker.value) {
      controller.showAttachmentPicker.value = false;
    }
    // Phones: tapping into the field brings the keyboard back in place of
    // the emoji panel rather than stacking the two.
    if (_focusNode.hasFocus && controller.showEmojiPicker.value && !kIsDesktop && !kIsWeb) {
      controller.showEmojiPicker.value = false;
    }
  }

  void textListener(bool subject) {
    // OPTIMIZATION: Debounce draft saving to avoid database writes on every keystroke
    if (!subject) {
      localController.debounceDraftSave?.cancel();
      localController.debounceDraftSave = Timer(const Duration(milliseconds: 500), () {
        unawaited(ChatsSvc.setChatTextFieldText(chat, controller.textController.text));
      });
    }

    // typing indicators and text change detection
    final newText = "${controller.subjectTextController.text}\n${controller.textController.text}";

    // OPTIMIZATION: Early exit if only selection changed (cursor moved), not text content
    if (newText == localController.oldText.value) {
      // Text unchanged, only update selection tracking for mentions
      if (!subject) {
        localController.oldTextFieldSelection.value = controller.textController.selection;
      }
      return;
    }

    if (!subject) {
      // Handle people arrow-keying or clicking into mentions
      String text = controller.textController.text;
      TextSelection selection = controller.textController.selection;

      // Work around an Android IME quirk where tapping the field while it already has
      // a collapsed cursor can report the new selection as a range anchored at the old
      // cursor position instead of collapsing to the tapped location. A plain tap should
      // never turn a collapsed cursor into a range, so treat this specific shape (base
      // pinned at the previous collapsed offset) as spurious and collapse it to the tap point.
      if (!selection.isCollapsed &&
          localController.oldTextFieldSelection.value.isCollapsed &&
          localController.oldTextFieldSelection.value.baseOffset == selection.baseOffset) {
        selection = TextSelection.collapsed(offset: selection.extentOffset);
        controller.textController.selection = selection;
      }

      if (selection.isCollapsed && selection.start != -1) {
        final behind = text.substring(0, selection.baseOffset);
        final behindMatches = MentionTextEditingController.escapingChar.allMatches(behind);
        if (behindMatches.length % 2 != 0) {
          // Assuming the rest of the code works, we're guaranteed to be inside a mention now
          final ahead = text.substring(selection.baseOffset);
          final aheadMatches = MentionTextEditingController.escapingChar.allMatches(ahead);

          // Now we determine which side of the mention to put the cursor on.
          // We can use the old selection to figure out if the user is moving left/right
          if (localController.oldTextFieldSelection.value.isCollapsed) {
            if (localController.oldTextFieldSelection.value.baseOffset > selection.baseOffset) {
              // moving left
              localController.oldTextFieldSelection.value = TextSelection.collapsed(offset: behindMatches.last.start);
              controller.textController.selection = localController.oldTextFieldSelection.value;
              return;
            } else if (localController.oldTextFieldSelection.value.baseOffset < selection.baseOffset) {
              // moving right
              localController.oldTextFieldSelection.value =
                  TextSelection.collapsed(offset: behind.length + aheadMatches.first.end);
              controller.textController.selection = localController.oldTextFieldSelection.value;
              return;
            }
          }

          // If we get here then we need to pick the closest side
          if (selection.baseOffset - behindMatches.last.end < aheadMatches.first.start - selection.baseOffset) {
            // moving left
            localController.oldTextFieldSelection.value = TextSelection.collapsed(offset: behindMatches.last.start);
            controller.textController.selection = localController.oldTextFieldSelection.value;
            return;
          } else {
            // Closer to right
            localController.oldTextFieldSelection.value =
                TextSelection.collapsed(offset: behind.length + aheadMatches.first.end);
            controller.textController.selection = localController.oldTextFieldSelection.value;
            return;
          }
        }
      }

      if (!selection.isCollapsed && localController.oldTextFieldSelection.value.baseOffset == selection.baseOffset) {
        if (localController.oldTextFieldSelection.value.extentOffset < selection.extentOffset) {
          // Means we're shift+selecting rightwards
          final behind = text.substring(0, selection.extentOffset);
          final ahead = text.substring(selection.extentOffset);
          final aheadMatches = MentionTextEditingController.escapingChar.allMatches(ahead);
          if (aheadMatches.length % 2 != 0) {
            // Assuming the rest of the code works, we're guaranteed to be inside a mention now
            localController.oldTextFieldSelection.value =
                TextSelection(baseOffset: selection.baseOffset, extentOffset: behind.length + aheadMatches.first.end);
            controller.textController.selection = localController.oldTextFieldSelection.value;
            return;
          }
        } else if (localController.oldTextFieldSelection.value.extentOffset > selection.extentOffset) {
          // Means we're shift+selecting leftwards
          final behind = text.substring(0, selection.extentOffset);
          final behindMatches = MentionTextEditingController.escapingChar.allMatches(behind);
          if (behindMatches.length % 2 != 0) {
            // Assuming the rest of the code works, we're guaranteed to be inside a mention now
            localController.oldTextFieldSelection.value =
                TextSelection(baseOffset: selection.baseOffset, extentOffset: behindMatches.last.start);
            controller.textController.selection = localController.oldTextFieldSelection.value;
            return;
          }
        }
      }

      localController.oldTextFieldSelection.value = controller.textController.selection;
    }

    localController.oldText.value = newText;
    // OpenBubbles routes typing indicators through `backend` (see
    // ConversationViewController.triggerTypingIndicator), which also carries the
    // staged iMessage app's icon. TypingIndicatorSvc talks to the BlueBubbles
    // server directly and would bypass rustpush entirely.
    if (newText.trim().isNotEmpty) {
      controller.triggerTypingIndicator();
    }

    // OPTIMIZATION: Only run expensive emoji/mention matching if relevant characters present
    final _controller = subject ? controller.subjectTextController : controller.textController;
    final newEmojiText = _controller.text;

    // Debounce emoji search to avoid running regex on every keystroke
    if (newEmojiText.contains(":")) {
      localController.debounceEmojiSearch?.cancel();
      localController.debounceEmojiSearch = Timer(const Duration(milliseconds: 150), () {
        TextFieldMatchHelper.processEmojiMatches(controller, _controller, subject);
      });
    } else {
      localController.debounceEmojiSearch?.cancel();
      controller.emojiMatches.value = [];
      controller.emojiSelectedIndex.value = 0;
    }

    // Debounce mention search to avoid running regex on every keystroke
    if (SettingsSvc.settings.enablePrivateAPI.value && !subject && newEmojiText.contains("@")) {
      localController.debounceMentionSearch?.cancel();
      localController.debounceMentionSearch = Timer(const Duration(milliseconds: 150), () {
        TextFieldMatchHelper.processMentionMatches(controller, _controller, subject);
      });
    } else {
      localController.debounceMentionSearch?.cancel();
      controller.mentionMatches.value = [];
      controller.mentionSelectedIndex.value = 0;
    }
  }

  @override
  void dispose() {
    final draftText = controller.textController.text.trim().isNotEmpty ? controller.textController.text : '';
    final draftAttachments = controller.pickedAttachments.where((e) => e.path != null).map((e) => e.path!).toList();
    // Update ChatState synchronously and fire DB save in the background.
    unawaited(ChatsSvc.setChatTextFieldText(chat, draftText));
    unawaited(ChatsSvc.setChatTextFieldAttachments(chat, draftAttachments));

    controller.focusNode.removeListener(_onFocusChange);
    controller.subjectFocusNode.removeListener(_onSubjectFocusChange);
    controller.textController.removeListener(_onTextChange);
    controller.subjectTextController.removeListener(_onSubjectTextChange);
    proxyController.dispose();
    recorderController?.dispose();
    _emojiScrollController.dispose();
    controller.showAttachmentPicker.value = false;
    localController.cancelAllTimers();
    Get.delete<ConversationTextFieldLocalController>();
    if (chat.autoSendTypingIndicators ?? SettingsSvc.settings.privateSendTypingIndicators.value) {
      TypingIndicatorSvc.stopTypingSilent(chat);
    }

    super.dispose();
  }

  Future<void> sendMessage({String? effect}) async {
    // A mention sits in the field as a one-character placeholder; the name and
    // any bold/italic/etc. live in annotations. Expand them here, as upstream
    // OpenBubbles did, or the name is sent as a blank and formatting is lost.
    final body = controller.textController.getFinalAnnotations();
    final hasRichText = body.runs.any((r) {
      final a = r.attributes;
      return a != null &&
          (a.mention != null ||
              a.bold == true ||
              a.italic == true ||
              a.underline == true ||
              a.strikethrough == true ||
              a.textEffect != null);
    });
    final text = hasRichText ? body.string : controller.textController.text;
    final scheduled = controller.scheduledDate.value;
    if (scheduled != null && scheduled.isBefore(DateTime.now())) {
      return showSnackbar("Error", "Pick a date in the future!");
    }
    // NOTE: OpenBubbles does not use the BlueBubbles server's scheduled-message
    // API. `scheduledDate` is read straight off the controller by SendAnimation
    // and set as `Message.dateScheduled`, which rustpush sends natively.
    if (text.isEmpty &&
        controller.subjectTextController.text.isEmpty &&
        !SettingsSvc.settings.privateAPIAttachmentSend.value &&
        !usingRustPush) {
      if (controller.replyToMessage != null) {
        return showSnackbar("Error", "Turn on Private API Attachment Send to send replies with media!");
      } else if (effect != null) {
        return showSnackbar("Error", "Turn on Private API Attachment Send to send effects with media!");
      }
    }
    if (effect == null && SettingsSvc.settings.enablePrivateAPI.value) {
      final cleansed = text.replaceAll("!", "").toLowerCase();
      switch (cleansed) {
        case "congratulations":
        case "congrats":
          effect = effectMap["confetti"];
          break;
        case "happy birthday":
          effect = effectMap["balloons"];
          break;
        case "happy new year":
          effect = effectMap["fireworks"];
          break;
        case "happy chinese new year":
        case "happy lunar new year":
          effect = effectMap["celebration"];
          break;
        case "pew pew":
          effect = effectMap["lasers"];
          break;
      }
    }
    // A staged iMessage app payload carries its own preview file, which takes
    // the place of the picked attachments for that send.
    final appPreview = controller.pickedApp.value?.$1;
    await controller.send(SendData(
      attachments: appPreview != null ? [appPreview] : controller.pickedAttachments,
      text: text,
      subject: controller.subjectTextController.text,
      replyGuid: controller.replyToMessage?.message.threadOriginatorGuid ?? controller.replyToMessage?.message.guid,
      replyPart: controller.replyToMessage?.partIndex,
      effectId: effect,
      attributedBody: hasRichText ? body : null,
    ));
    controller.pickedApp.value = null;
    controller.pickedAttachments.clear();
    controller.textController.clear();
    controller.subjectTextController.clear();
    controller.replyToMessage = null;
    controller.scheduledDate.value = null;
    controller.clearTypingState();
    localController.debounceTyping = null;
    // Clear the draft now that the message has been sent.
    unawaited(ChatsSvc.setChatTextFieldText(chat, ''));
    unawaited(ChatsSvc.setChatTextFieldAttachments(chat, []));
  }

  Future<void> openFullCamera({String type = 'camera'}) async {
    bool granted = (await Permission.camera.request()).isGranted;
    if (!granted) {
      showSnackbar("Error", "Camera access was denied!");
      return;
    }

    if (type == 'video') {
      final micGranted = (await Permission.microphone.request()).isGranted;
      if (!micGranted) {
        showSnackbar("Error", "Microphone access was denied!");
        return;
      }
    }

    final XFile? file;
    if (type == 'video') {
      file = await ImagePicker().pickVideo(source: ImageSource.camera);
    } else {
      file = await ImagePicker().pickImage(source: ImageSource.camera);
    }

    if (file != null) {
      controller.pickedAttachments.add(PlatformFile(
        path: file.path,
        name: file.path.split('/').last,
        size: await file.length(),
        bytes: await file.readAsBytes(),
      ));
    }
  }

  /// Material skin, after Google Messages: one pill holding the "+" (an X
  /// while the tray is open), the text, and the emoji and gallery buttons;
  /// beside it a round button that records a voice note, or sends when there
  /// is something to send.
  Widget _googleComposerRow(BuildContext context) {
    final scheme = context.theme.colorScheme;
    // The pill's one-line height: TextFieldComponent pads one line of bubble
    // text by 12.5 on each side. Measured with the live font and text scale
    // so the button beside it always matches, whatever the text size.
    final line = TextPainter(
      text: TextSpan(text: "Ag", style: context.theme.extension<BubbleText>()!.bubbleText),
      textDirection: TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
    )..layout();
    final pillHeight = line.height + 25;
    Widget pillIcon(IconData icon, String tooltip, VoidCallback onTap) => IconButton(
          tooltip: tooltip,
          icon: Icon(icon, size: 24, color: scheme.onSurfaceVariant),
          visualDensity: VisualDensity.compact,
          onPressed: onTap,
        );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Expanded(
            child: Stack(
              alignment: Alignment.centerLeft,
              clipBehavior: Clip.none,
              children: [
                TextFieldComponent(
                  key: controller.textFieldKey,
                  subjectTextController: controller.subjectTextController,
                  textController: controller.textController,
                  controller: controller,
                  recorderController: recorderController,
                  sendMessage: sendMessage,
                  borderRadius: 28,
                  leading: Padding(
                    padding: const EdgeInsets.only(left: 6),
                    child: Obx(() => pillIcon(
                          showAttachmentPicker ? Icons.close : Icons.add_circle_outline,
                          showAttachmentPicker ? "Close" : "Attach",
                          controller.toggleAttachmentPicker,
                        )),
                  ),
                  trailing: Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // While the emoji panel is up this becomes a keyboard
                        // button that switches back, as in Google Messages.
                        Obx(() => controller.showEmojiPicker.value
                            ? pillIcon(Icons.keyboard_outlined, "Keyboard", controller.toggleEmojiPicker)
                            : pillIcon(Icons.emoji_emotions_outlined, "Emoji", controller.toggleEmojiPicker)),
                        pillIcon(Icons.image_outlined, "Photos", () async {
                          final files = await ImagePicker().pickMultiImage();
                          for (final file in files) {
                            final size = await file.length();
                            if (size / 1024000 > 1000) {
                              showSnackbar("Error", "This file is over 1 GB! Please compress it before sending.");
                              continue;
                            }
                            controller.pickedAttachments.add(PlatformFile(
                              path: file.path,
                              name: file.path.split('/').last,
                              size: size,
                              bytes: null,
                            ));
                          }
                        }),
                      ],
                    ),
                  ),
                ),
                if (!kIsWeb)
                  Positioned(
                    top: 0,
                    bottom: 0,
                    child: TextFieldRecordingOverlay(
                      controller: controller,
                      recorderController: recorderController,
                    ),
                  ),
                SendAnimation(parentController: controller),
              ],
            ),
          ),
          const SizedBox(width: 8),
          // Voice note at rest; turns into the send button, in the accent
          // colour, as soon as there is something to send.
          ValueListenableBuilder<TextEditingValue>(
            valueListenable: controller.textController,
            builder: (context, value, child) => Obx(() {
              final canSend = value.text.isNotEmpty ||
                  controller.subjectTextController.text.isNotEmpty ||
                  controller.pickedAttachments.isNotEmpty ||
                  controller.pickedApp.value != null;
              final recording = controller.showRecording.value;
              // Same height as the one-line pill beside it, so the two line
              // up top and bottom; the row is bottom-aligned, so when the
              // field grows the button stays by the last line, as in Google
              // Messages.
              return AnimatedContainer(
                duration: const Duration(milliseconds: 150),
                width: pillHeight,
                height: pillHeight,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: canSend && !recording ? scheme.primary : scheme.surfaceContainerHighest,
                ),
                child: child,
              );
            }),
            child: Center(
              child: TextFieldSuffix(
                subjectTextController: controller.subjectTextController,
                textController: controller.textController,
                controller: controller,
                recorderController: recorderController,
                sendMessage: sendMessage,
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Obx(() => Padding(
          padding: EdgeInsets.only(
            bottom: showAttachmentPicker ? 0 : 10.0,
            top: 10.0,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ComposerSuggestions(controller: controller),
              if (material && !kIsDesktop && !kIsWeb)
                _googleComposerRow(context)
              else
              Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                TextFieldIconBar(controller: controller, localController: localController),
                Expanded(
                  child: Stack(
                    alignment: Alignment.centerLeft,
                    clipBehavior: Clip.none,
                    children: [
                      TextFieldComponent(
                        key: controller.textFieldKey,
                        subjectTextController: controller.subjectTextController,
                        textController: controller.textController,
                        controller: controller,
                        recorderController: recorderController,
                        sendMessage: sendMessage,
                      ),
                      if (!kIsWeb)
                        Positioned(
                          top: 0,
                          bottom: 0,
                          child: TextFieldRecordingOverlay(
                            controller: controller,
                            recorderController: recorderController,
                          ),
                        ),
                      SendAnimation(parentController: controller),
                    ],
                  ),
                ),
                if (iOS || material) const SizedBox(width: 10),
                if (samsung)
                  Padding(
                    padding: const EdgeInsets.only(right: 5.0),
                    child: TextFieldSuffix(
                      subjectTextController: controller.subjectTextController,
                      textController: controller.textController,
                      controller: controller,
                      recorderController: recorderController,
                      sendMessage: sendMessage,
                    ),
                  ),
              ]),
              Builder(builder: (context) {
                // Capture width outside the Obx lambda so the reactive builder does not
                // register a MediaQuery.of dependency and rebuild on keyboard animation frames.
                // sizeOf only notifies on actual display-size changes (rotation / resize).
                final pickerWidth = MediaQuery.sizeOf(context).width;
                return Obx(() => AnimatedSize(
                      duration: const Duration(milliseconds: 250),
                      curve: Curves.easeIn,
                      alignment: Alignment.bottomCenter,
                      child: !showAttachmentPicker
                          ? SizedBox(width: pickerWidth)
                          : Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const SizedBox(height: 8),
                                AttachmentPicker(
                                  controller: controller,
                                  googleStyle: material && !kIsDesktop && !kIsWeb,
                                ),
                              ],
                            ),
                    ));
              }),
              TextFieldEmojiPickerSection(
                controller: controller,
                proxyController: proxyController,
                emojiScrollController: _emojiScrollController,
                emojiPickerHeight: emojiPickerHeight,
                emojiColumns: emojiColumns,
              ),
            ],
          ),
        ));
  }
}
