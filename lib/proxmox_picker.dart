import 'package:flutter/material.dart';

import 'proxmox.dart';

class ProxmoxPicker extends StatefulWidget {
  const ProxmoxPicker(
    this.machines,
    this.saved, {
    super.key,
    this.single = false,
  });
  final List<ProxmoxVm> machines;
  final Set<int> saved;
  final bool single;

  @override
  State<ProxmoxPicker> createState() => _ProxmoxPickerState();
}

class _ProxmoxPickerState extends State<ProxmoxPicker> {
  final chosen = <ProxmoxVm>{};
  String filter = '';

  @override
  Widget build(BuildContext context) {
    final results = widget.machines
        .where(
          (vm) =>
              '${vm.name} ${vm.node} ${vm.id}'.toLowerCase().contains(filter),
        )
        .toList();
    return AlertDialog(
      insetPadding: const EdgeInsets.all(16),
      title: Text(
        widget.single ? 'Choose a virtual machine' : 'Add virtual machines',
      ),
      content: SizedBox(
        width: 420,
        height: 410,
        child: Column(
          children: [
            TextField(
              decoration: const InputDecoration(
                prefixIcon: Icon(Icons.search),
                hintText: 'Name, node or VM ID',
              ),
              onChanged: (value) =>
                  setState(() => filter = value.trim().toLowerCase()),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: results.isEmpty
                  ? const Center(child: Text('No matching VMs'))
                  : ListView.builder(
                      itemCount: results.length,
                      itemBuilder: (context, index) {
                        final vm = results[index];
                        final saved = widget.saved.contains(vm.id);
                        final enabled = vm.running && !saved;
                        final subtitle =
                            'VM ${vm.id} · ${vm.node} · ${vm.status}${saved ? " · Saved" : ""}';
                        return CheckboxListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(vm.name, overflow: TextOverflow.ellipsis),
                          subtitle: Text(subtitle),
                          value: chosen.contains(vm),
                          onChanged: !enabled
                              ? null
                              : (value) => setState(() {
                                  if (widget.single) chosen.clear();
                                  if (value == true) {
                                    chosen.add(vm);
                                  } else {
                                    chosen.remove(vm);
                                  }
                                }),
                        );
                      },
                    ),
            ),
            if (chosen.length > 1)
              Text(
                'Connect to ${chosen.first.name} and save the other VMs.',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              )
            else if (!widget.machines.any((vm) => vm.running))
              const Text('Start a VM in Proxmox VE to open its console.')
            else if (widget.machines.every(
              (vm) => !vm.running || widget.saved.contains(vm.id),
            ))
              const Text('All running VMs are already saved.'),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: chosen.isEmpty
              ? null
              : () => Navigator.pop(context, chosen.toList()),
          child: Text(widget.single ? 'Save' : 'Save & connect'),
        ),
      ],
    );
  }
}
