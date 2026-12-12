import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/widgets/menu_group.dart';
import '../image_gen_models.dart';
import '../image_gen_provider.dart';
import 'model_fields.dart';
import 'rows.dart' as rows;

/// Connection-field rows for xAI Imagine. The endpoint is optional — empty
/// falls back to `https://api.x.ai`, so an xAI-compatible proxy can be pointed
/// at without any other change.
List<Widget> buildXaiConnectionFields(
  ImageGenSettings s,
  ValueChanged<ImageGenSettings> onUpdate,
  VoidCallback onAuthAdmission,
) {
  return [
    _XaiEndpointField(
      endpoint: s.xai.endpoint,
      onSave: (value) =>
          onUpdate(s.copyWith(xai: s.xai.copyWith(endpoint: value))),
    ),
    _XaiKeyField(endpoint: s.xai.endpoint, onAdmission: onAuthAdmission),
  ];
}

class _XaiEndpointField extends StatefulWidget {
  const _XaiEndpointField({required this.endpoint, required this.onSave});

  final String endpoint;
  final ValueChanged<String> onSave;

  @override
  State<_XaiEndpointField> createState() => _XaiEndpointFieldState();
}

class _XaiEndpointFieldState extends State<_XaiEndpointField> {
  late final _draft = TextEditingController(text: widget.endpoint);

  @override
  void didUpdateWidget(covariant _XaiEndpointField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.endpoint != oldWidget.endpoint &&
        widget.endpoint != _draft.text) {
      _draft.text = widget.endpoint;
    }
  }

  @override
  Widget build(BuildContext context) => MenuFieldItem(
    label: 'imggen_endpoint'.tr(),
    controller: _draft,
    placeholder: XaiConstants.defaultEndpoint,
    suffix: IconButton(
      tooltip: 'Save endpoint',
      icon: const Icon(Icons.check),
      onPressed: () => widget.onSave(_draft.text.trim()),
    ),
  );

  @override
  void dispose() {
    _draft.dispose();
    super.dispose();
  }
}

class _XaiKeyField extends ConsumerStatefulWidget {
  const _XaiKeyField({required this.endpoint, required this.onAdmission});

  final String endpoint;
  final VoidCallback onAdmission;

  @override
  ConsumerState<_XaiKeyField> createState() => _XaiKeyFieldState();
}

class _XaiKeyFieldState extends ConsumerState<_XaiKeyField> {
  final _draft = TextEditingController();
  bool _busy = false;

  Future<void> _commit({required bool clear}) async {
    final input = clear ? '' : _draft.text;
    if (_busy || (!clear && input.trim().isEmpty)) return;
    _draft.clear();
    widget.onAdmission();
    setState(() => _busy = true);
    try {
      await ref
          .read(imageXaiAuthProvider.notifier)
          .setApiKey(input, endpoint: widget.endpoint);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void didUpdateWidget(covariant _XaiKeyField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.endpoint != widget.endpoint) _draft.clear();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(imageXaiCredentialOwnerProvider, (_, _) => _draft.clear());
    final auth = ref.watch(imageXaiAuthProvider);
    final savedEndpoint = ref.watch(
      imageGenSettingsProvider.select((value) => value.value?.xai.endpoint),
    );
    final endpointSaved = savedEndpoint == widget.endpoint;
    final summary = auth.value;
    return MenuFieldItem(
      label: 'imggen_api_key'.tr(),
      controller: _draft,
      obscure: true,
      placeholder: 'Enter a replacement key',
      helper: !endpointSaved
          ? 'Save the endpoint before replacing the key'
          : _busy
          ? 'Saving protected key…'
          : auth.isLoading
          ? 'Reading protected storage…'
          : summary?.unknownCommit == true
          ? 'Protected write outcome unknown'
          : summary?.unavailable == true || auth.hasError
          ? 'Protected storage unavailable'
          : summary?.retired == true
          ? 'Key action retired; check the saved endpoint'
          : summary?.configured == true
          ? 'Key configured for this endpoint (not validated)'
          : 'No key configured for this endpoint',
      helperIsError: summary?.unavailable == true || summary?.retired == true,
      suffix: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: 'Replace key',
            icon: const Icon(Icons.save_outlined),
            onPressed: !endpointSaved || _busy || auth.isLoading
                ? null
                : () => _commit(clear: false),
          ),
          IconButton(
            tooltip: 'Clear protected key',
            icon: const Icon(Icons.key_off_outlined),
            onPressed: _busy || auth.isLoading
                ? null
                : () => _commit(clear: true),
          ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    _draft.dispose();
    super.dispose();
  }
}

/// Model-field rows for xAI Imagine. `quality` is only offered for the model
/// family that accepts it — see [XaiConstants.supportsQuality].
List<Widget> buildXaiModelFields(
  ImageGenSettings s, {
  required bool isFetching,
  required VoidCallback onFetchModels,
  required ValueChanged<ImageGenSettings> onUpdate,
  required ShowOptionsCallback showOptions,
}) {
  final config = s.xai;

  return [
    rows.ImageGenTextFieldItem(
      label: 'imggen_model'.tr(),
      value: config.model,
      hint: 'grok-imagine-image-2.0',
      onChanged: (v) => onUpdate(s.copyWith(xai: config.copyWith(model: v))),
      suffix: rows.ImageGenFetchButton(
        isFetching: isFetching,
        onPressed: onFetchModels,
      ),
    ),
    MenuSelectorItem(
      label: 'imggen_aspect_ratio'.tr(),
      currentValue: config.aspectRatio,
      onTap: () => showOptions<String>(
        title: 'imggen_aspect_ratio'.tr(),
        items: XaiConstants.aspectRatios,
        labelBuilder: (v) => v,
        isSelected: (v) => config.aspectRatio == v,
        onSelected: (v) =>
            onUpdate(s.copyWith(xai: config.copyWith(aspectRatio: v))),
      ),
    ),
    MenuSelectorItem(
      label: 'imggen_image_size'.tr(),
      currentValue: config.resolution.toUpperCase(),
      onTap: () => showOptions<String>(
        title: 'imggen_image_size'.tr(),
        items: XaiConstants.resolutions,
        labelBuilder: (v) => v.toUpperCase(),
        isSelected: (v) => config.resolution == v,
        onSelected: (v) =>
            onUpdate(s.copyWith(xai: config.copyWith(resolution: v))),
      ),
    ),
    if (XaiConstants.supportsQuality(config.model))
      MenuSelectorItem(
        label: 'imggen_quality'.tr(),
        currentValue: config.quality == 'low'
            ? 'imggen_quality_low'.tr()
            : 'imggen_quality_medium'.tr(),
        onTap: () => showOptions<String>(
          title: 'imggen_quality'.tr(),
          items: XaiConstants.qualities,
          labelBuilder: (v) => v == 'low'
              ? 'imggen_quality_low'.tr()
              : 'imggen_quality_medium'.tr(),
          isSelected: (v) => config.quality == v,
          onSelected: (v) =>
              onUpdate(s.copyWith(xai: config.copyWith(quality: v))),
        ),
      ),
  ];
}
