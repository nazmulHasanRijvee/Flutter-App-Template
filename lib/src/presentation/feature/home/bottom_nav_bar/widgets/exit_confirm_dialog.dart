import 'package:material_ui/material_ui.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';

import '../../../../core/theme/theme.dart';

class ExitConfirmDialog extends StatelessWidget {
  const ExitConfirmDialog({super.key});

  @override
  Widget build(BuildContext context) {
    final colors = context.color;

    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: EdgeInsets.symmetric(horizontal: 32.w),

      child: Container(
        decoration: BoxDecoration(
          color: colors.scaffoldBackground.withValues(alpha: 0.96),

          borderRadius: BorderRadius.circular(24.r),

          border: Border.all(
            color: colors.primary.withValues(alpha: 0.15),
          ),

          boxShadow: [
            BoxShadow(
              color: colors.primary.withValues(alpha: 0.08),
              blurRadius: 32,
              spreadRadius: 4,
              offset: const Offset(0, 8),
            ),
          ],
        ),

        padding: EdgeInsets.symmetric(horizontal: 24.w, vertical: 28.h),
        
        child: Column(
          mainAxisSize: MainAxisSize.min,

          children: [
            // Icon badge
            Container(
              padding: EdgeInsets.all(16.r),

              decoration: BoxDecoration(
                color: colors.primary.withValues(alpha: 0.15),
                shape: BoxShape.circle,
                border: Border.all(
                  color: colors.primary.withValues(alpha: 0.2),
                ),
              ),

              child: Image.asset("assets/icon.png", width: 28.r, height: 28.r),
            ),

            20.verticalSpace,

            Text(
              'Exit App?',
              style: TextStyle(
                fontWeight: FontWeight.bold,
                fontSize: 18.sp,
                color: colors.text.primary,
                letterSpacing: 0.3,
              ),
            ),

            10.verticalSpace,

            Text(
              'Are you sure you want to close the application?',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 13.sp,
                color: colors.text.secondary,
                height: 1.5,
              ),
            ),

            24.verticalSpace,

            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: () => Navigator.of(context).pop(false),

                    style: OutlinedButton.styleFrom(
                      padding: EdgeInsets.symmetric(vertical: 14.h),
                      side: BorderSide(color: colors.border),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12.r),
                      ),
                    ),

                    child: Text(
                      'Cancel',
                      style: TextStyle(
                        fontSize: 13.sp,
                        fontWeight: FontWeight.w600,
                        color: colors.text.primary,
                      ),
                    ),
                  ),
                ),

                12.horizontalSpace,

                Expanded(
                  child: FilledButton(
                    onPressed: () => Navigator.of(context).pop(true),

                    style: FilledButton.styleFrom(
                      backgroundColor: colors.error.withValues(alpha: 0.85),
                      padding: EdgeInsets.symmetric(vertical: 14.h),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12.r),
                      ),
                    ),
                    
                    child: Text(
                      'Exit',
                      style: TextStyle(
                        fontSize: 13.sp,
                        fontWeight: FontWeight.w600,
                        color: colors.onPrimary,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
