import 'package:flutter/material.dart';

import 'design.dart' as design;

enum FileAction {
  preview('Quick Look', Icons.visibility_outlined),
  edit('Edit text', Icons.edit_note),
  info('Get Info', Icons.info_outline),
  export('Prepare drag out', Icons.open_in_new),
  download('Download', Icons.download_outlined),
  duplicate('Duplicate', Icons.copy_all),
  select('Select', Icons.check_box_outlined),
  rename('Rename', Icons.drive_file_rename_outline),
  copy('Copy', Icons.copy_rounded),
  cut('Cut', Icons.content_cut_rounded),
  paste('Paste here', Icons.content_paste_rounded),
  into('Paste into folder', Icons.folder_copy_outlined),
  create('New folder', Icons.create_new_folder_outlined),
  delete('Delete', Icons.delete_outline_rounded);

  final String label;
  final IconData icon;
  const FileAction(this.label, this.icon);
}

Future<FileAction?> fileMenu(
  BuildContext context,
  Offset? position,
  String title,
  List<FileAction> actions,
) {
  final danger = Theme.of(context).colorScheme.error;
  Widget row(FileAction action) {
    final color = action == FileAction.delete ? danger : null;
    return Row(
      children: [
        Icon(action.icon, color: color, size: 21),
        const SizedBox(width: 14),
        Flexible(
          child: Text(action.label, style: TextStyle(color: color)),
        ),
      ],
    );
  }

  if (position != null) {
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    return showMenu<FileAction>(
      context: context,
      position: RelativeRect.fromRect(
        overlay.globalToLocal(position) & Size.zero,
        Offset.zero & overlay.size,
      ),
      items: [
        for (final action in actions)
          PopupMenuItem(value: action, child: row(action)),
      ],
    );
  }
  return showModalBottomSheet<FileAction>(
    context: context,
    showDragHandle: true,
    useSafeArea: true,
    isScrollControlled: true,
    builder: (context) => SafeArea(
      child: ListView(
        shrinkWrap: true,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 0, 18, 10),
            child: Text(
              title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.titleMedium,
            ),
          ),
          const Divider(height: 1),
          for (final action in actions)
            ListTile(
              title: row(action),
              onTap: () => Navigator.pop(context, action),
            ),
        ],
      ),
    ),
  );
}

Future<bool?> confirmFileDelete(
  BuildContext context,
  String path,
  List<String> names,
) => showDialog<bool>(
  context: context,
  builder: (context) => AlertDialog(
    scrollable: true,
    title: design.DialogHeading(
      Icons.delete_outline_rounded,
      names.length == 1 ? 'Delete item?' : 'Delete ${names.length} items?',
    ),
    content: SizedBox(
      width: 360,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(path, maxLines: 2, overflow: TextOverflow.ellipsis),
          const SizedBox(height: 12),
          for (final name in names.take(6))
            Text('• $name', maxLines: 2, overflow: TextOverflow.ellipsis),
          if (names.length > 6) Text('and ${names.length - 6} more'),
          const SizedBox(height: 16),
          const Text(
            'This permanently deletes the selected items and all folder contents from the server. You can’t undo this.',
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        autofocus: true,
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        style: FilledButton.styleFrom(
          backgroundColor: Theme.of(context).colorScheme.error,
          foregroundColor: Theme.of(context).colorScheme.onError,
        ),
        onPressed: () => Navigator.pop(context, true),
        child: const Text('Delete'),
      ),
    ],
  ),
);
