import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:medito/constants/constants.dart';
import 'package:medito/l10n/app_localizations.dart';
import 'package:medito/providers/audiobookshelf/abs_providers.dart';
import 'package:medito/routes/routes.dart';
import 'package:medito/services/audiobookshelf/abs_client.dart';
import 'package:medito/services/audiobookshelf/abs_source.dart';
import 'package:medito/widgets/adaptive/adaptive_page_body.dart';

/// The user's Audiobookshelf server: the address and key until one is set,
/// then its courses, grouped by the folder above them. A course opens as any
/// other course does, where it can be played, downloaded and saved.
class AudiobookshelfView extends ConsumerWidget {
  const AudiobookshelfView({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final status = ref.watch(absStatusProvider);
    final connected = status.value?.connected ?? false;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Audiobookshelf'),
        actions: [
          if (connected)
            PopupMenuButton<void>(
              key: const ValueKey('abs_menu'),
              itemBuilder: (context) => [
                PopupMenuItem(
                  key: const ValueKey('abs_disconnect'),
                  // The source updates the status whatever happens, so the
                  // screen shows what is left; a key that could not be
                  // cleared is said, because the screen stays connected.
                  onTap: () async {
                    final source = ref.read(absSourceProvider);
                    final messenger = ScaffoldMessenger.of(context);
                    final message = AppLocalizations.of(
                      context,
                    )!.absErrorStorage;
                    try {
                      await source.disconnect();
                    } catch (_) {
                      messenger.showSnackBar(SnackBar(content: Text(message)));
                    }
                  },
                  child: Text(AppLocalizations.of(context)!.absDisconnect),
                ),
              ],
            ),
        ],
      ),
      body: AdaptivePageBody(
        maxWidth: 640,
        child: switch (status) {
          AsyncData(:final value) when value.connected => _Courses(
            status: value,
          ),
          AsyncData() || AsyncError() => const _ConnectForm(),
          _ => const Center(child: CircularProgressIndicator()),
        },
      ),
    );
  }
}

class _ConnectForm extends ConsumerStatefulWidget {
  const _ConnectForm();

  @override
  ConsumerState<_ConnectForm> createState() => _ConnectFormState();
}

class _ConnectFormState extends ConsumerState<_ConnectForm> {
  final _url = TextEditingController();
  final _key = TextEditingController();
  bool _busy = false;
  AbsFailure? _failure;

  @override
  void dispose() {
    _url.dispose();
    _key.dispose();
    super.dispose();
  }

  Future<void> _connect() async {
    setState(() {
      _busy = true;
      _failure = null;
    });
    try {
      await ref.read(absSourceProvider).connect(_url.text, _key.text);
    } on AbsException catch (e) {
      if (mounted) setState(() => _failure = e.failure);
    } catch (_) {
      if (mounted) setState(() => _failure = AbsFailure.storage);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final error = switch (_failure) {
      AbsFailure.unreachable => l10n.absErrorUnreachable,
      AbsFailure.unauthorized => l10n.absErrorUnauthorized,
      AbsFailure.server => l10n.absErrorServer,
      AbsFailure.storage => l10n.absErrorStorage,
      null => null,
    };
    return ListView(
      padding: EdgeInsets.fromLTRB(
        padding16,
        padding16,
        padding16,
        MediaQuery.paddingOf(context).bottom + padding24,
      ),
      children: [
        TextField(
          key: const ValueKey('abs_url'),
          controller: _url,
          enabled: !_busy,
          keyboardType: TextInputType.url,
          autocorrect: false,
          textInputAction: TextInputAction.next,
          decoration: InputDecoration(
            labelText: l10n.absServerUrl,
            hintText: 'https://',
            helperText: AbsCredentials.isOpenHttp(_url.text)
                ? l10n.absHttpWarning
                : null,
            helperMaxLines: 3,
          ),
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: padding16),
        TextField(
          key: const ValueKey('abs_key'),
          controller: _key,
          enabled: !_busy,
          obscureText: true,
          autocorrect: false,
          enableSuggestions: false,
          textInputAction: TextInputAction.done,
          onSubmitted: (_) => _connect(),
          decoration: InputDecoration(
            labelText: l10n.absApiKey,
            helperText: l10n.absApiKeyHint,
            helperMaxLines: 3,
            errorText: error,
            errorMaxLines: 3,
          ),
        ),
        const SizedBox(height: padding24),
        FilledButton(
          key: const ValueKey('abs_connect'),
          onPressed: _busy ? null : _connect,
          child: _busy
              ? const SizedBox.square(
                  dimension: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text(l10n.absConnect),
        ),
      ],
    );
  }
}

class _Courses extends ConsumerStatefulWidget {
  const _Courses({required this.status});

  final AbsStatus status;

  @override
  ConsumerState<_Courses> createState() => _CoursesState();
}

class _CoursesState extends ConsumerState<_Courses> {
  late Future<List<({String heading, List<AbsCourseRow> courses})>> _sections;

  /// The server refused the key on the last read, so the list may be stale.
  bool _keyRefused = false;

  @override
  void initState() {
    super.initState();
    final source = ref.read(absSourceProvider);
    _sections = source.sections();
    // Read the server once on opening; what is on the device shows first.
    _refresh();
  }

  Future<void> _refresh() async {
    final source = ref.read(absSourceProvider);
    var refused = false;
    try {
      await source.refresh();
    } catch (e) {
      // Any other failure shows as the list staying as it was; a refused key
      // is said, because only disconnecting and connecting again fixes it.
      refused = e is AbsException && e.failure == AbsFailure.unauthorized;
    }
    if (mounted) {
      setState(() {
        _keyRefused = refused;
        _sections = source.sections();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = Theme.of(context);
    return RefreshIndicator(
      onRefresh: _refresh,
      child: FutureBuilder(
        future: _sections,
        builder: (context, snapshot) {
          final sections = snapshot.data ?? const [];
          return ListView(
            key: const ValueKey('abs_courses'),
            padding: EdgeInsets.only(
              bottom: MediaQuery.paddingOf(context).bottom + padding24,
            ),
            children: [
              ListTile(
                title: Text(widget.status.host ?? ''),
                subtitle: widget.status.username.isEmpty
                    ? null
                    : Text(l10n.absSignedInAs(widget.status.username)),
              ),
              if (_keyRefused)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: padding16,
                    vertical: padding8,
                  ),
                  child: Text(
                    l10n.absErrorUnauthorized,
                    key: const ValueKey('abs_key_refused'),
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                ),
              if (snapshot.connectionState == ConnectionState.done &&
                  sections.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(padding16),
                  child: Text(l10n.absEmpty),
                ),
              for (final section in sections) ...[
                if (section.heading.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      padding16,
                      padding24,
                      padding16,
                      padding8,
                    ),
                    child: Text(
                      section.heading,
                      style: theme.textTheme.titleSmall?.copyWith(
                        color: theme.colorScheme.primary,
                      ),
                    ),
                  ),
                for (final course in section.courses)
                  ListTile(
                    key: ValueKey('abs_course_${course.pack.id}'),
                    title: Text(course.pack.title),
                    subtitle: Text(
                      [
                        if ((course.pack.subtitle ?? '').isNotEmpty)
                          course.pack.subtitle!,
                        l10n.courseSessionCount(course.sessions),
                      ].join(' · '),
                    ),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    onTap: () => handleNavigation(
                      TypeConstants.pack,
                      [course.pack.id],
                      context,
                      ref: ref,
                    ),
                  ),
              ],
            ],
          );
        },
      ),
    );
  }
}
