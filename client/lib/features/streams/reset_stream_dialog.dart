import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/api_client.dart';
import '../../data/models.dart';
import '../../state/providers.dart';
import '../../theme/app_theme.dart';

/// Body copy for the Empty Stream confirm. [transferCount] of the
/// [transactionCount] transactions are transfers whose other side will
/// be deleted too.
String resetStreamMessage({
  required String streamName,
  required int transactionCount,
  int transferCount = 0,
}) {
  final n = transactionCount;
  final noun = n == 1 ? 'transaction' : 'transactions';
  final buf = StringBuffer(
    'This will permanently delete all $n $noun in “$streamName” '
    "and can't be undone.",
  );
  if (transferCount > 0) {
    final t = transferCount;
    buf.write(
      t == 1
          ? ' 1 of these is a transfer; its matching transaction in the '
                'other stream will also be permanently deleted.'
          : ' $t of these are transfers; their matching transactions in '
                'other streams will also be permanently deleted.',
    );
  }
  return buf.toString();
}

/// Confirms a permanent delete of every transaction in [streamName].
Future<bool> showResetStreamDialog(
  BuildContext context, {
  required String streamName,
  required int transactionCount,
  int transferCount = 0,
}) async {
  final result = await showDialog<bool>(
    context: context,
    builder: (context) {
      final theme = Theme.of(context);
      return AlertDialog(
        key: const ValueKey('reset-stream-dialog'),
        // A long message scrolls on a short screen or at a large text size.
        scrollable: true,
        title: const Text('Empty stream?'),
        content: Text(
          resetStreamMessage(
            streamName: streamName,
            transactionCount: transactionCount,
            transferCount: transferCount,
          ),
        ),
        actions: [
          TextButton(
            key: const ValueKey('reset-stream-cancel'),
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const ValueKey('reset-stream-confirm'),
            style: FilledButton.styleFrom(
              backgroundColor: theme.colorScheme.error,
              foregroundColor: theme.colorScheme.onError,
            ),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Empty'),
          ),
        ],
      );
    },
  );
  return result ?? false;
}

/// Tells the user this stream has nothing to empty.
Future<void> showNoTransactionsToDelete(BuildContext context) {
  return showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      key: const ValueKey('reset-stream-empty-dialog'),
      title: const Text('Empty Stream'),
      content: const Text('No transactions to delete'),
      actions: [
        TextButton(
          key: const ValueKey('reset-stream-empty-close'),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Close'),
        ),
      ],
    ),
  );
}

/// The Empty Stream menu row used on the Home card and in the timeline
/// More menu. [enabled] is false when the stream has no transactions.
/// Uses a painted eraser (not an icon-font glyph) so it stays visible
/// on browsers that drop some Material Icons codepoints even when they
/// are in the release subset — the same reason category folders use a
/// custom [FolderGlyph]. Material has no eraser icon. The row stays
/// normal-coloured; Delete stream keeps the trash icon and danger style.
MenuItemButton resetStreamMenuItem({
  Key? key,
  required BuildContext context,
  required bool enabled,
  required VoidCallback onPressed,
}) {
  return MenuItemButton(
    key: key,
    leadingIcon: const EraserGlyph(key: ValueKey('empty-stream-icon')),
    onPressed: enabled ? onPressed : null,
    child: Text(enabled ? 'Empty Stream' : 'No transactions to delete'),
  );
}

/// A stroked eraser, painted rather than taken from the Material icon
/// font, so Empty Stream always has a visible leading mark.
class EraserGlyph extends StatelessWidget {
  const EraserGlyph({super.key, this.color, this.size});

  final Color? color;
  final double? size;

  @override
  Widget build(BuildContext context) {
    final theme = IconTheme.of(context);
    final s = size ?? theme.size ?? 24;
    final c =
        color ??
        theme.color ??
        Theme.of(context).iconTheme.color ??
        AppTheme.text;
    return SizedBox(
      width: s,
      height: s,
      child: CustomPaint(painter: _EraserGlyphPainter(color: c)),
    );
  }
}

class _EraserGlyphPainter extends CustomPainter {
  const _EraserGlyphPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final s = size.shortestSide;
    if (s <= 0) return;
    final stroke = (s * 0.1).clamp(1.2, 1.8);
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeJoin = StrokeJoin.round
      ..strokeCap = StrokeCap.round
      ..isAntiAlias = true;

    canvas.save();
    canvas.translate(s / 2, s / 2);
    // Tilted like a held rubber; rounded body + ferrule band.
    canvas.rotate(-0.70);
    canvas.translate(-s / 2, -s / 2);
    final pad = stroke * 0.7;
    final rect = RRect.fromLTRBR(
      s * 0.30,
      pad + s * 0.08,
      s * 0.70,
      s - pad - s * 0.08,
      Radius.circular(s * 0.12),
    );
    canvas.drawRRect(rect, paint);
    final bandY = rect.top + rect.height * 0.36;
    canvas.drawLine(Offset(rect.left, bandY), Offset(rect.right, bandY), paint);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _EraserGlyphPainter old) => old.color != color;
}

/// Loads the stream's transactions if needed, confirms, then empties
/// the stream. Returns whether the empty ran.
Future<bool> confirmAndResetStream(
  BuildContext context,
  WidgetRef ref, {
  required BudgetStream stream,
  List<BudgetEvent>? events,
}) async {
  List<BudgetEvent> list;
  try {
    list = events ?? await ref.read(eventsProvider(stream.id).future);
  } catch (error) {
    if (context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(friendlyError(error))));
    }
    return false;
  }
  if (!context.mounted) return false;
  if (list.isEmpty) {
    await showNoTransactionsToDelete(context);
    return false;
  }
  final transfers = [
    for (final t in list)
      if (t.isTransfer) t,
  ].length;
  final ok = await showResetStreamDialog(
    context,
    streamName: stream.name,
    transactionCount: list.length,
    transferCount: transfers,
  );
  if (!ok || !context.mounted) return false;
  try {
    await ref.read(streamsProvider.notifier).resetEvents(stream.id);
  } catch (error) {
    if (context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(friendlyError(error))));
    }
    return false;
  }
  if (context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          list.length == 1
              ? 'Deleted 1 transaction in “${stream.name}”.'
              : 'Deleted ${list.length} transactions in “${stream.name}”.',
        ),
      ),
    );
  }
  return true;
}
