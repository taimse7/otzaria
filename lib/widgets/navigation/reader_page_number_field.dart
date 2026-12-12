import 'package:flutter/material.dart';
import 'package:otzaria/widgets/text/rtl_text_field.dart';
import 'package:otzaria/widgets/navigation/app_top_bar.dart';
import 'package:otzaria/widgets/controls/action_buttons.dart';

/// Shared editable, one-based page indicator. It owns only presentation state;
/// the reader retains responsibility for navigation and document lifetime.
class ReaderPageNumberField extends StatefulWidget {
  const ReaderPageNumberField({
    super.key,
    required this.pageNumber,
    required this.pageCount,
    required this.onNavigate,
    this.enabled = true,
  });

  final int pageNumber;
  final int pageCount;
  final ValueChanged<int> onNavigate;
  final bool enabled;

  @override
  State<ReaderPageNumberField> createState() => _ReaderPageNumberFieldState();
}

class _ReaderPageNumberFieldState extends State<ReaderPageNumberField> {
  final _textController = TextEditingController();
  final _focusNode = FocusNode();
  bool _isEditing = false;

  @override
  void initState() {
    super.initState();
    _focusNode.addListener(() {
      if (!_focusNode.hasFocus && _isEditing) {
        setState(() => _isEditing = false);
      }
    });
  }

  @override
  void dispose() {
    _textController.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _handleSubmitted(String value) {
    final page = int.tryParse(value);
    if (page != null && widget.enabled && widget.pageCount > 0) {
      widget.onNavigate(page.clamp(1, widget.pageCount));
    }
    setState(() => _isEditing = false);
  }

  @override
  Widget build(BuildContext context) {
    if (widget.pageCount < 1) return const SizedBox.shrink();
    final pageNumber = widget.pageNumber;
    final pageCount = widget.pageCount;
    return AppTopBarField(child: _buildContent(context, pageNumber, pageCount));
  }

  Widget _buildContent(BuildContext context, int pageNumber, int pageCount) {
    return Center(
      child: _isEditing
          ? SizedBox(
              width: 65,
              child: RtlTextField(
                controller: _textController,
                focusNode: _focusNode,
                enabled: widget.enabled,
                keyboardType: TextInputType.number,
                textAlign: TextAlign.center,
                style: AppTopBar.titleStyle(context),
                decoration: InputDecoration(
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 4,
                    vertical: 0,
                  ),
                  isDense: true,
                  hintText: '1-$pageCount',
                ),
                onSubmitted: _handleSubmitted,
              ),
            )
          : ActionButton.ghost(
              tooltip: 'הזן מספר דף',
              text: '$pageNumber/$pageCount',
              onPressed: !widget.enabled ? null : () {
                setState(() {
                  _isEditing = true;
                  _textController.text = pageNumber.toString();
                });
                // Ensure the text is selected when editing starts
                Future.delayed(const Duration(milliseconds: 50), () {
                  if (!mounted || !_isEditing || !widget.enabled) return;
                  _focusNode.requestFocus();
                  _textController.selection = TextSelection(
                    baseOffset: 0,
                    extentOffset: _textController.text.length,
                  );
                });
              },
            ),
    );
  }
}
