import 'package:material_ui/material_ui.dart';

import 'localization.dart';

String? validateDownloadLink(String? value, AppLocalizations l10n) {
  final link = value?.trim() ?? '';
  final uri = Uri.tryParse(link);
  if (uri == null ||
      (uri.scheme != 'https' && uri.scheme != 'http') ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      link.length > 8192 ||
      RegExp(r'\s').hasMatch(link)) {
    return l10n.dialogLinkInvalid;
  }
  return null;
}

Future<bool> confirmHttpLink(BuildContext context, Uri uri) async {
  if (uri.scheme != 'http') return true;
  return await showDialog<bool>(
        context: context,
        builder: (context) {
          final l10n = context.l10n;
          return AlertDialog(
            scrollable: true,
            icon: Icon(
              Icons.lock_open_rounded,
              color: Theme.of(context).colorScheme.error,
            ),
            title: Text(l10n.dialogHttpTitle),
            content: SizedBox(
              width: 360,
              child: Text(
                l10n.dialogHttpMessage(uri.host),
                style: const TextStyle(height: 1.6),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text(l10n.dialogContinue),
              ),
              FilledButton(
                autofocus: true,
                onPressed: () => Navigator.pop(context, false),
                child: Text(l10n.dialogCancel),
              ),
            ],
          );
        },
      ) ??
      false;
}

class ReplaceLinkDialog extends StatefulWidget {
  const ReplaceLinkDialog({super.key, required this.name});
  final String name;

  @override
  State<ReplaceLinkDialog> createState() => _ReplaceLinkDialogState();
}

class _ReplaceLinkDialogState extends State<ReplaceLinkDialog> {
  final form = GlobalKey<FormState>();
  final input = TextEditingController();

  @override
  void dispose() {
    input.dispose();
    super.dispose();
  }

  Future<void> submit() async {
    if (ModalRoute.of(context)?.isCurrent != true ||
        !form.currentState!.validate()) {
      return;
    }
    final url = input.text.trim();
    final allowed = await confirmHttpLink(context, Uri.parse(url));
    if (mounted && allowed) Navigator.pop(context, url);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return AlertDialog(
      title: Text(l.rowReplaceLink),
      scrollable: true,
      content: SizedBox(
        width: 460,
        child: Form(
          key: form,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(widget.name, style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 8),
              Text(l.replaceHint),
              const SizedBox(height: 20),
              TextFormField(
                key: const Key('replacementLink'),
                controller: input,
                autofocus: true,
                autocorrect: false,
                enableSuggestions: false,
                keyboardType: TextInputType.url,
                decoration: InputDecoration(
                  prefixIcon: const Icon(Icons.link_rounded),
                  labelText: l.dialogLink,
                  hintText: 'https://',
                  errorMaxLines: 2,
                ),
                validator: (s) => validateDownloadLink(s, l),
                onFieldSubmitted: (_) => submit(),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l.dialogCancel),
        ),
        FilledButton(onPressed: submit, child: Text(l.replaceSubmit)),
      ],
    );
  }
}
