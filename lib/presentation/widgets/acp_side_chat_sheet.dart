import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../domain/services/acp_model_provider_store.dart';
import '../../domain/services/acp_side_chat.dart';
import '../../domain/services/user_engagement.dart';
import 'acp_markdown.dart';

/// Shows an independent conversation above the main chat. Returns whether
/// the first question was answered, so a failed launch preserves the draft.
Future<bool> showAcpSideChatSheet(
  BuildContext context, {
  required AcpSideChat chat,
  required String question,
  required String agent,
}) async {
  var answered = false;
  try {
    await showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      builder: (context) => _SideChatSheet(
        chat: chat,
        question: question,
        agent: agent,
        onAnswered: () => answered = true,
      ),
    );
    return answered;
  } finally {
    // The route can still be animating away when the next prompt starts.
    unawaited(chat.close());
  }
}

class _SideChatSheet extends StatefulWidget {
  const _SideChatSheet({
    required this.chat,
    required this.question,
    required this.agent,
    required this.onAnswered,
  });

  final AcpSideChat chat;
  final String question;
  final String agent;
  final VoidCallback onAnswered;

  @override
  State<_SideChatSheet> createState() => _SideChatSheetState();
}

class _SideChatSheetState extends State<_SideChatSheet> {
  final _field = TextEditingController();
  final _scroll = ScrollController();
  final _turns = <({String question, ValueNotifier<String> answer})>[];
  bool _busy = false;
  String? _failure;
  bool _scrollScheduled = false;

  @override
  void initState() {
    super.initState();
    if (widget.question.isNotEmpty) unawaited(_ask(widget.question));
  }

  @override
  void dispose() {
    _field.dispose();
    _scroll.dispose();
    for (final turn in _turns) {
      turn.answer.dispose();
    }
    super.dispose();
  }

  void _follow({bool force = false}) {
    if (_scrollScheduled ||
        (!force && _scroll.hasClients && _scroll.position.extentAfter > 48)) {
      return;
    }
    _scrollScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scrollScheduled = false;
      if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
  }

  Future<void> _ask(String text) async {
    final question = text.trim();
    if (question.isEmpty || _busy || _failure != null) return;
    final answer = ValueNotifier('');
    setState(() {
      _busy = true;
      _turns.add((question: question, answer: answer));
      _field.clear();
    });
    _follow(force: true);
    try {
      await widget.chat.ask(question, (value) {
        if (!mounted) return;
        answer.value = value;
        _follow();
      });
      if (mounted) widget.onAnswered();
    } on AcpModelProviderException {
      _failure = 'Couldn’t apply the saved settings. Check Model providers in the main chat before trying again.';
    } on Object {
      _failure = 'Couldn’t finish this side chat. Close it and try again.';
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _follow();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final compact = MediaQuery.sizeOf(context).height - keyboard < 240;
    final close = IconButton(
      tooltip: 'Close side chat',
      icon: const Icon(Icons.close),
      onPressed: () => Navigator.of(context).pop(),
    );
    return Padding(
      padding: EdgeInsets.only(bottom: keyboard),
      child: SafeArea(
        top: false,
        child: FractionallySizedBox(
          heightFactor: compact ? 1 : 0.82,
          child: Column(
            children: [
              if (!compact || _failure != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 6, 6, 6),
                  child: Row(
                    children: [
                      Icon(
                        Icons.forum_outlined,
                        color: colors.primary,
                        size: 20,
                      ),
                      const SizedBox(width: 10),
                      Text('Side chat', style: theme.textTheme.titleMedium),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          widget.agent,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall,
                        ),
                      ),
                      close,
                    ],
                  ),
                ),
              const Divider(height: 1),
              Expanded(
                child: SelectionArea(
                  child: ListView(
                    controller: _scroll,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 20,
                      vertical: 12,
                    ),
                    children: [
                      Text(
                        'Uses recent context from the main chat. Questions and '
                        'answers stay separate. The agent may save this session.',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                      for (final turn in _turns) ...[
                        Align(
                          alignment: AlignmentDirectional.centerEnd,
                          child: Container(
                            margin: const EdgeInsets.only(top: 16, bottom: 12),
                            padding: const EdgeInsets.symmetric(
                              vertical: 10,
                              horizontal: 14,
                            ),
                            decoration: BoxDecoration(
                              color: colors.surfaceContainerHighest,
                              borderRadius: BorderRadius.circular(18),
                            ),
                            child: Text(turn.question),
                          ),
                        ),
                        ValueListenableBuilder(
                          valueListenable: turn.answer,
                          builder: (context, text, _) => text.isEmpty
                              ? const SizedBox.shrink()
                              : AcpMarkdown(
                                  data: text,
                                  isStreaming: _busy && turn == _turns.last,
                                ),
                        ),
                      ],
                      if (_busy)
                        const RepaintBoundary(
                          child: LinearProgressIndicator(
                            semanticsLabel: 'Answering side question',
                          ),
                        ),
                      if (_failure case final message?)
                        Text(message, style: TextStyle(color: colors.error)),
                    ],
                  ),
                ),
              ),
              if (_failure == null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 6, 12, 12),
                  child: TextField(
                    controller: _field,
                    autofocus: widget.question.isEmpty,
                    textInputAction: TextInputAction.send,
                    onChanged: (_) =>
                        UserEngagementMonitor.instance.recordInteraction(),
                    onSubmitted: _ask,
                    decoration: InputDecoration(
                      hintText: _turns.isEmpty
                          ? 'Ask a side question'
                          : 'Ask a follow-up',
                      prefixIcon: compact ? close : null,
                      suffixIcon: IconButton(
                        tooltip: 'Send side question',
                        onPressed: _busy ? null : () => _ask(_field.text),
                        icon: const Icon(Icons.arrow_upward_rounded),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
