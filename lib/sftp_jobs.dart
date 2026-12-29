import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';

import 'hermes.dart';
import 'sftp.dart';

enum JobState { queued, running, paused, complete, failed, canceled }

typedef TransferWork = Future<void> Function(SftpTransfer task);

class SftpJob {
  final String id, name, operation;
  final TransferWork work;
  final bool retryable;
  final Future<void> Function()? cleanup;
  final stopwatch = Stopwatch();
  final result = Completer<bool>();
  SftpJob(
    this.id,
    this.name,
    this.operation,
    this.work,
    this.retryable,
    this.cleanup,
  );
  JobState state = JobState.queued;
  SftpTransfer? task;
  int done = 0, total = 0;
  String? error;
  bool get finished => state.index >= JobState.complete.index;
  double get rate => stopwatch.elapsedMilliseconds < 300
      ? 0
      : done * 1000 / stopwatch.elapsedMilliseconds;
  Map<String, Object?> get summary => {
    'id': id,
    'name': name,
    'operation': operation,
    'state': state.name,
    'done': done,
    'total': total,
    'rate': rate,
    'error': error,
    'retry':
        retryable && (state == JobState.failed || state == JobState.canceled),
  };
  Future<void> release() async {
    try {
      await cleanup?.call();
    } catch (_) {}
  }
}

// Each connection has an independent worker, even when its tab is hidden.
class SftpQueue {
  final SftpClient Function() client;
  final VoidCallback changed;
  final List<SftpJob> jobs = [];
  SftpQueue(this.client, this.changed);
  int serial = 0;
  bool closed = false, running = false;
  final throttle = Stopwatch()..start();

  SftpJob add(
    String operation,
    String name,
    TransferWork work, {
    bool retryable = true,
    Future<void> Function()? cleanup,
  }) {
    final job = SftpJob(
      (++serial).toString(),
      name,
      operation,
      work,
      retryable,
      cleanup,
    );
    jobs.add(job);
    while (jobs.where((j) => j.finished).length > 24) {
      jobs.remove(jobs.firstWhere((j) => j.finished));
    }
    changed();
    unawaited(_pump());
    return job;
  }

  void control(String id, String action) {
    final job = jobs.where((j) => j.id == id).firstOrNull;
    if (job == null || closed) return;
    switch (action) {
      case 'retry':
        if (job.finished && job.state != JobState.complete && job.retryable) {
          jobs.remove(job);
          add(job.operation, job.name, job.work);
        }
        return;
      case 'clear':
        if (job.finished) jobs.remove(job);
      case 'pause':
        if (job.state != JobState.running && job.state != JobState.queued) {
          return;
        }
        job.state = JobState.paused;
        job.stopwatch.stop();
        job.task?.pause();
      case 'resume':
        if (job.state != JobState.paused) return;
        job.state = job.task == null ? JobState.queued : JobState.running;
        if (job.task != null) job.stopwatch.start();
        job.task?.resume();
      case 'cancel':
        if (job.finished) return;
        if (job.task != null) {
          job.task!.canceled = true;
        } else {
          job.state = JobState.canceled;
          job.result.complete(false);
          unawaited(job.release());
        }
    }
    changed();
    unawaited(_pump());
  }

  Future<void> _pump() async {
    if (running || closed) return;
    running = true;
    try {
      while (!closed) {
        final job = jobs.where((j) => j.state == JobState.queued).firstOrNull;
        if (job == null) break;
        job.state = JobState.running;
        job.stopwatch.start();
        try {
          job.task = SftpTransfer(client(), (n, total) {
            if (closed) return;
            if (n < job.done) job.stopwatch.reset();
            job.done = n;
            job.total = total;
            if (throttle.elapsedMilliseconds >= 150) {
              throttle.reset();
              changed();
            }
          });
          changed();
          await job.work(job.task!);
          job.state = JobState.complete;
        } catch (e) {
          job.state = job.task?.canceled == true
              ? JobState.canceled
              : JobState.failed;
          job.error = e is Problem
              ? e.message
              : e is FileSystemException
              ? 'Check the destination, available space and existing names.'
              : 'Check permissions, the connection and existing names.';
        } finally {
          job.task = null;
          job.stopwatch.stop();
          job.result.complete(job.state == JobState.complete);
          await job.release();
          if (!closed) changed();
        }
      }
    } finally {
      running = false;
    }
  }

  void close() {
    closed = true;
    for (final job in jobs.where((j) => !j.finished)) {
      if (job.task != null) {
        job.task!.canceled = true;
      } else {
        job.result.complete(false);
        unawaited(job.release());
      }
    }
  }
}
