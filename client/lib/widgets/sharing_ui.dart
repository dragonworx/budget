import 'package:flutter/material.dart';

import '../data/models.dart';
import '../theme/app_theme.dart';

/// Round avatar for a [UserRef] (picture, else initials).
class RefAvatar extends StatelessWidget {
  const RefAvatar(this.user, {super.key, this.radius = 14});
  final UserRef user;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final pic = user.pictureUrl;
    final has = pic != null && pic.isNotEmpty;
    return Tooltip(
      message: user.email,
      child: CircleAvatar(
        radius: radius,
        backgroundColor: AppTheme.overlay,
        foregroundImage: has ? NetworkImage(pic) : null,
        onForegroundImageError: has ? (_, _) {} : null,
        child: Text(
          user.initials,
          style: TextStyle(
            fontSize: radius * 0.75,
            fontWeight: FontWeight.w600,
            color: AppTheme.text,
          ),
        ),
      ),
    );
  }
}

/// Small "Viewer" / "Editor" / "Owner" chip.
class RoleChip extends StatelessWidget {
  const RoleChip(this.role, {super.key, this.dense = false});
  final Role role;

  /// A 16px-tall chip (10px label on a 12px line) for a 16px text row,
  /// such as a grid card's name line, so it is not cut off.
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final color = switch (role) {
      Role.owner => AppTheme.accent,
      Role.editor => AppTheme.violet,
      Role.viewer => AppTheme.textFaint,
    };
    return Container(
      key: ValueKey('role-chip-${role.name}'),
      padding: dense
          ? const EdgeInsets.symmetric(horizontal: 6, vertical: 1)
          : const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color.withValues(alpha: 0.45)),
      ),
      child: Text(
        role.label,
        style: TextStyle(
          fontSize: dense ? 10 : 11,
          height: dense ? 1.2 : null,
          color: color,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}
