import 'dart:io';

import 'package:flutter/material.dart';

import '../app_controller.dart';
import '../config/settings.dart';
import '../storage/face_store.dart';

/// The labeling tab: sort detected faces into per-person folders so the app can
/// name repeat visitors. Confirmed labels move the crop into `faces/<Person>/`,
/// which is also where confident auto-matches are filed — the folders grow into
/// the training set the recognizer is rebuilt from.
class FacesScreen extends StatefulWidget {
  const FacesScreen({
    super.key,
    required this.controller,
    required this.settings,
  });

  final AppController controller;
  final Settings settings;

  @override
  State<FacesScreen> createState() => _FacesScreenState();
}

class _FacesScreenState extends State<FacesScreen> {
  FaceStore get _store => widget.controller.faceStore;

  List<File> _inbox = [];
  List<String> _people = [];
  final Map<String, int> _counts = {};
  final Map<String, FaceMatch?> _suggestions = {};
  bool _loading = true;
  bool _busy = false;

  /// Active tag filter: null = all groups, [_kUntagged] = only untagged people,
  /// otherwise a specific tag. Capitalised so it can never equal a real
  /// (lower-cased) tag.
  static const String _kUntagged = 'Untagged';
  String? _tagFilter;

  @override
  void initState() {
    super.initState();
    _load();
    // Live-refresh when new faces are filed (e.g. someone at the door), even
    // while this tab is off-screen in the IndexedStack.
    widget.controller.facesRevision.addListener(_onFacesChanged);
  }

  @override
  void dispose() {
    widget.controller.facesRevision.removeListener(_onFacesChanged);
    super.dispose();
  }

  void _onFacesChanged() {
    if (mounted && !_loading) _load();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    final inbox = await _store.inboxCrops();
    final people = await _store.personNames();
    _counts.clear();
    for (final p in people) {
      _counts[p] = (await _store.cropsFor(p)).length;
    }
    // Precompute suggestions for the inbox so each tile can show a hint.
    _suggestions.clear();
    for (final f in inbox) {
      _suggestions[f.path] = await _store.suggestFor(
        f.path,
        widget.settings.faceMatchThreshold,
      );
    }
    if (!mounted) return;
    setState(() {
      _inbox = inbox;
      _people = people;
      _loading = false;
    });
  }

  Future<void> _reindex() async {
    setState(() => _busy = true);
    final n = await _store.reindex();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Re-learned $n labeled face(s)')),
    );
    setState(() => _busy = false);
    await _load();
  }

  Future<void> _assign(File crop, String label) async {
    await _store.assign(crop.path, label);
    await _load();
  }

  /// Discards an irrelevant crop (kept in _trash), with an undo.
  Future<void> _discard(File crop) async {
    final trashed = await _store.discardCrop(crop.path);
    await _load();
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: const Text('Face discarded'),
          action: SnackBarAction(
            label: 'Undo',
            onPressed: () async {
              await _store.restoreCrop(trashed);
              await _load();
            },
          ),
        ),
      );
  }

  Future<void> _openCrop(File crop) async {
    final suggestion = _suggestions[crop.path];
    final full = await _store.fullFor(crop.path);
    if (!mounted) return;
    final action = await showModalBottomSheet<_SheetResult>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _LabelSheet(
        crop: crop,
        full: full,
        people: _people,
        suggestion: suggestion,
      ),
    );
    if (action == null) return;
    if (action.delete) {
      await _discard(crop);
    } else if (action.label != null && action.label!.isNotEmpty) {
      await _assign(crop, action.label!);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Faces'),
        actions: [
          IconButton(
            tooltip: 'Re-learn from folders',
            onPressed: _busy ? null : _reindex,
            icon: _busy
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.model_training),
          ),
          IconButton(
            tooltip: 'Reload',
            onPressed: _loading ? null : _load,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : RefreshIndicator(
              onRefresh: _load,
              child: ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  if (!widget.settings.faceRecognitionEnabled)
                    const Card(
                      child: ListTile(
                        leading: Icon(Icons.info_outline),
                        title: Text('Face recognition is off'),
                        subtitle: Text('Enable it in Settings to capture faces.'),
                      ),
                    ),
                  _sectionTitle(context, 'Needs a name', _inbox.length),
                  const SizedBox(height: 4),
                  if (_inbox.isNotEmpty)
                    const _EmptyHint(
                      'Tap to label · long-press to discard an irrelevant face.',
                    ),
                  const SizedBox(height: 4),
                  if (_inbox.isEmpty)
                    const _EmptyHint(
                      'No unlabeled faces. New callers will appear here.',
                    )
                  else
                    _grid(_inbox, showSuggestion: true),
                  const SizedBox(height: 24),
                  _sectionTitle(context, 'People', _people.length),
                  const SizedBox(height: 8),
                  if (_people.isEmpty)
                    const _EmptyHint('No one labeled yet.')
                  else
                    ..._peopleGroups(),
                ],
              ),
            ),
    );
  }

  Widget _sectionTitle(BuildContext context, String text, int count) => Row(
    children: [
      Text(text, style: Theme.of(context).textTheme.titleMedium),
      const SizedBox(width: 8),
      Text('$count', style: Theme.of(context).textTheme.bodySmall),
    ],
  );

  // Fixed-size tiles in a Wrap rather than a shrink-wrapped GridView: a
  // GridView misbehaves (renders one giant box) when nested inside the
  // group + person ExpansionTiles, whereas a Wrap of sized tiles is robust at
  // any nesting depth.
  static const double _tileW = 104;
  static const double _tileH = 128;

  Widget _grid(List<File> crops, {bool showSuggestion = false}) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final crop in crops)
          SizedBox(
            width: _tileW,
            height: _tileH,
            child: _FaceTile(
              crop: crop,
              suggestion: showSuggestion ? _suggestions[crop.path] : null,
              onTap: () => _openCrop(crop),
              onLongPress: () => _discard(crop),
            ),
          ),
      ],
    );
  }

  /// Groups labeled people by tag, plus an "Untagged" group. A person with
  /// several tags appears under each. Returns tag -> people, ordered with named
  /// tags first (alphabetical) and Untagged last.
  Map<String, List<String>> _groupedPeople() {
    final groups = <String, List<String>>{};
    for (final p in _people) {
      final tags = _store.tagsFor(p);
      if (tags.isEmpty) {
        groups.putIfAbsent(_kUntagged, () => []).add(p);
      } else {
        for (final t in tags) {
          groups.putIfAbsent(t, () => []).add(p);
        }
      }
    }
    return groups;
  }

  List<Widget> _peopleGroups() {
    final groups = _groupedPeople();
    final tags = groups.keys.where((k) => k != _kUntagged).toList()..sort();
    final ordered = [...tags, if (groups.containsKey(_kUntagged)) _kUntagged];

    // Filter chips: All + each tag + Untagged (only worth showing once tags
    // exist; before that everyone is simply untagged).
    final widgets = <Widget>[];
    if (tags.isNotEmpty) {
      widgets.add(
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            FilterChip(
              label: const Text('All'),
              selected: _tagFilter == null,
              onSelected: (_) => setState(() => _tagFilter = null),
            ),
            for (final t in ordered)
              FilterChip(
                label: Text('$t (${groups[t]!.length})'),
                selected: _tagFilter == t,
                onSelected: (on) =>
                    setState(() => _tagFilter = on ? t : null),
              ),
          ],
        ),
      );
      widgets.add(const SizedBox(height: 8));
    }

    final shown = _tagFilter == null
        ? ordered
        : ordered.where((k) => k == _tagFilter).toList();

    for (final key in shown) {
      final people = groups[key]!;
      final label = key == _kUntagged ? 'Untagged' : key;
      widgets.add(
        Card(
          child: ExpansionTile(
            key: PageStorageKey('group/$key/${_tagFilter ?? 'all'}'),
            expandedCrossAxisAlignment: CrossAxisAlignment.start,
            initiallyExpanded: _tagFilter == key || shown.length == 1,
            leading: Icon(
              key == _kUntagged ? Icons.label_off_outlined : Icons.label,
            ),
            title: Text('$label · ${people.length} '
                '${people.length == 1 ? 'person' : 'people'}'),
            childrenPadding: const EdgeInsets.symmetric(horizontal: 8),
            children: [for (final p in people) _personTile(p)],
          ),
        ),
      );
    }
    return widgets;
  }

  Widget _personTile(String person) {
    final tags = _store.tagsFor(person);
    return Card(
      child: ExpansionTile(
        expandedCrossAxisAlignment: CrossAxisAlignment.start,
        leading: const CircleAvatar(child: Icon(Icons.person)),
        title: Text(person),
        subtitle: Text(
          '${_counts[person] ?? 0} photo(s)'
          '${tags.isEmpty ? '' : ' · ${tags.join(', ')}'}',
        ),
        childrenPadding: const EdgeInsets.all(12),
        children: [
          Row(
            children: [
              Text('Tags', style: Theme.of(context).textTheme.labelLarge),
              const Spacer(),
              TextButton.icon(
                onPressed: () => _editTag(person),
                icon: const Icon(Icons.add, size: 18),
                label: const Text('Add tag'),
              ),
            ],
          ),
          if (tags.isEmpty)
            const Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                padding: EdgeInsets.only(bottom: 4),
                child: Text('No tags yet (e.g. family, neighbours).'),
              ),
            )
          else
            Wrap(
              spacing: 8,
              children: [
                for (final t in tags)
                  Chip(
                    label: Text(t),
                    onDeleted: () async {
                      await _store.removeTag(person, t);
                      if (mounted) setState(() {});
                    },
                  ),
              ],
            ),
          const Divider(),
          FutureBuilder<List<File>>(
            future: _store.cropsFor(person),
            builder: (context, snap) {
              final crops = snap.data ?? const <File>[];
              if (crops.isEmpty) {
                return const Padding(
                  padding: EdgeInsets.all(8),
                  child: Text('No photos.'),
                );
              }
              return _grid(crops);
            },
          ),
        ],
      ),
    );
  }

  Future<void> _editTag(String person) async {
    final controller = TextEditingController();
    final existing = _store.allTags();
    final picked = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Tag $person'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: controller,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: 'New tag',
                hintText: 'family, neighbours, friends…',
              ),
              onSubmitted: (v) => Navigator.of(ctx).pop(v.trim()),
            ),
            if (existing.isNotEmpty) ...[
              const SizedBox(height: 12),
              Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  'Existing',
                  style: Theme.of(context).textTheme.labelSmall,
                ),
              ),
              const SizedBox(height: 4),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  for (final t in existing)
                    ActionChip(
                      label: Text(t),
                      onPressed: () => Navigator.of(ctx).pop(t),
                    ),
                ],
              ),
            ],
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(controller.text.trim()),
            child: const Text('Add'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (picked != null && picked.isNotEmpty) {
      await _store.addTag(person, picked);
      if (mounted) setState(() {});
    }
  }
}

class _FaceTile extends StatelessWidget {
  const _FaceTile({
    required this.crop,
    required this.onTap,
    this.onLongPress,
    this.suggestion,
  });

  final File crop;
  final FaceMatch? suggestion;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      onLongPress: onLongPress,
      borderRadius: BorderRadius.circular(10),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: Stack(
          fit: StackFit.expand,
          children: [
            Image.file(crop, fit: BoxFit.cover),
            if (suggestion != null)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: Container(
                  color: Colors.black.withValues(alpha: 0.55),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 3,
                  ),
                  child: Text(
                    '${suggestion!.label} '
                    '${(suggestion!.score * 100).round()}%',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 11, color: Colors.white),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _SheetResult {
  const _SheetResult({this.label, this.delete = false});
  final String? label;
  final bool delete;
}

class _LabelSheet extends StatefulWidget {
  const _LabelSheet({
    required this.crop,
    required this.people,
    this.full,
    this.suggestion,
  });

  final File crop;
  final File? full;
  final List<String> people;
  final FaceMatch? suggestion;

  @override
  State<_LabelSheet> createState() => _LabelSheetState();
}

class _LabelSheetState extends State<_LabelSheet> {
  final _newName = TextEditingController();

  @override
  void dispose() {
    _newName.dispose();
    super.dispose();
  }

  void _confirm(String label) =>
      Navigator.of(context).pop(_SheetResult(label: label));

  @override
  Widget build(BuildContext context) {
    final s = widget.suggestion;
    return Padding(
      padding: EdgeInsets.only(
        left: 16,
        right: 16,
        top: 8,
        bottom: MediaQuery.of(context).viewInsets.bottom + 16,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // The complete camera picture, with the detected face inset in the
          // corner. Falls back to just the crop if no full frame was kept.
          Center(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: Stack(
                children: [
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 260),
                    child: Image.file(
                      widget.full ?? widget.crop,
                      fit: BoxFit.contain,
                    ),
                  ),
                  if (widget.full != null)
                    Positioned(
                      left: 8,
                      bottom: 8,
                      child: Container(
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: Colors.white70, width: 2),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: Image.file(
                          widget.crop,
                          width: 64,
                          height: 64,
                          fit: BoxFit.cover,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          if (s != null) ...[
            Text(
              'Looks like ${s.label} (${(s.score * 100).round()}%)',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            FilledButton.icon(
              onPressed: () => _confirm(s.label),
              icon: const Icon(Icons.check),
              label: Text('Yes, this is ${s.label}'),
            ),
            const Divider(height: 24),
          ],
          if (widget.people.isNotEmpty) ...[
            Text(
              'Assign to someone',
              style: Theme.of(context).textTheme.labelLarge,
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final p in widget.people)
                  ActionChip(label: Text(p), onPressed: () => _confirm(p)),
              ],
            ),
            const SizedBox(height: 16),
          ],
          TextField(
            controller: _newName,
            decoration: const InputDecoration(
              labelText: 'New person',
              hintText: 'Type a name and press Add',
              border: OutlineInputBorder(),
            ),
            onSubmitted: (v) {
              if (v.trim().isNotEmpty) _confirm(v.trim());
            },
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  onPressed: () {
                    final v = _newName.text.trim();
                    if (v.isNotEmpty) _confirm(v);
                  },
                  icon: const Icon(Icons.person_add),
                  label: const Text('Add'),
                ),
              ),
              const SizedBox(width: 12),
              OutlinedButton.icon(
                onPressed: () => Navigator.of(
                  context,
                ).pop(const _SheetResult(delete: true)),
                icon: const Icon(Icons.block),
                label: const Text('Discard'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _EmptyHint extends StatelessWidget {
  const _EmptyHint(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 12),
    child: Text(text, style: Theme.of(context).textTheme.bodyMedium),
  );
}
