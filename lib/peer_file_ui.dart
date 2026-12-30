import 'dart:async';

import 'package:flutter/material.dart';

import 'peer_files.dart';
import 'hermes.dart';

class FileProgressDialog extends StatefulWidget {
  final PeerFileJob job;
  const FileProgressDialog(this.job, {super.key});
  @override
  State<FileProgressDialog> createState() => _FileProgressState();
}

class _FileProgressState extends State<FileProgressDialog> {
  String label = 'Preparing…';
  double progress = 0;
  bool done = false;
  String? failure;
  @override
  void initState() {
    super.initState();
    widget.job.progress = (name, fraction) {
      if (mounted) {
        setState(() {
          label = name;
          progress = fraction;
        });
      }
    };
    unawaited(run());
  }

  Future<void> run() async {
    try {
      final result = await widget.job.run();
      done = true;
      if (mounted) Navigator.pop(context, result);
    } catch (e) {
      done = true;
      if (!mounted) return;
      if (widget.job.canceled) {
        Navigator.pop(context);
        return;
      }
      setState(() => failure = explain(e));
    }
  }

  @override
  void dispose() {
    widget.job.progress = null;
    if (!done) widget.job.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final job = widget.job;
    final receiving = job.mode.startsWith('receive') || job.mode == 'copy';
    return PopScope(
      canPop: done,
      child: AlertDialog(
        scrollable: true,
        icon: Icon(
          failure != null
              ? Icons.error_outline
              : receiving
              ? Icons.file_download_outlined
              : Icons.file_upload_outlined,
        ),
        title: Text(
          failure != null
              ? 'Transfer stopped'
              : job.mode.endsWith('Clipboard')
              ? 'Share clipboard'
              : receiving
              ? 'Receiving files'
              : 'Sending files',
        ),
        content: SizedBox(
          width: 330,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                failure ?? (job.canceled ? 'Canceling…' : label),
                maxLines: 5,
                overflow: TextOverflow.ellipsis,
              ),
              if (failure == null) ...[
                const SizedBox(height: 14),
                LinearProgressIndicator(
                  value: progress == 0 ? null : progress,
                  borderRadius: BorderRadius.circular(4),
                ),
                const SizedBox(height: 8),
                Text(
                  progress == 0
                      ? 'Keep this screen open'
                      : '${(progress * 100).floor()}%',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: done
                ? () => Navigator.pop(context)
                : job.finishing || job.canceled
                ? null
                : () => setState(job.cancel),
            child: Text(done ? 'Close' : 'Cancel'),
          ),
        ],
      ),
    );
  }
}
