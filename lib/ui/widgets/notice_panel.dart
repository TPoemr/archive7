import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/state/app_state.dart';
import '../../core/theme/theme_extension.dart';
import '../../core/router.dart';
import '../icons/a7_icons.dart';
import './file_table.dart';

class A7NoticePanel extends StatelessWidget {
  const A7NoticePanel({super.key});

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final st = context.watch<AppState>();

    return Material(
      color: Colors.transparent,
      child: Container(
        width: 320,
        constraints: const BoxConstraints(maxHeight: 380),
        decoration: BoxDecoration(
          color: a7.panel,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: a7.line),
          boxShadow: a7.shadow3,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(13, 11, 13, 9),
              child: Row(
                children: [
                  Text(
                    '通知',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: a7.t1,
                      fontFamily: 'Inter',
                    ),
                  ),
                  const Spacer(),
                  if (st.unreadCount > 0)
                    A7Tag(text: '${st.unreadCount} 条未读', color: a7.brand),
                ],
              ),
            ),
            Divider(height: 1, color: a7.line),
            if (st.notices.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 30),
                child: Column(
                  children: [
                    A7Icon(A7Icons.bell, size: 26, color: a7.t4),
                    const SizedBox(height: 9),
                    Text(
                      '暂无通知',
                      style: TextStyle(
                          fontSize: 12, color: a7.t3, fontFamily: 'Inter'),
                    ),
                  ],
                ),
              )
            else
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  padding: EdgeInsets.zero,
                  itemCount: st.notices.length,
                  itemBuilder: (context, i) {
                    final n = st.notices[i];
                    return InkWell(
                      onTap: () {
                        st.navigate(_viewOf(n.view));
                        st.toggleNoticePanel();
                      },
                      child: Container(
                        padding: const EdgeInsets.fromLTRB(13, 10, 13, 10),
                        decoration: BoxDecoration(
                          border: Border(bottom: BorderSide(color: a7.line2)),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            A7Icon(n.icon, size: 15, color: a7.brand),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Flexible(
                                        child: Text(
                                          n.title,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.w600,
                                            color: a7.t1,
                                            fontFamily: 'Inter',
                                          ),
                                        ),
                                      ),
                                      if (n.unread) ...[
                                        const SizedBox(width: 6),
                                        Container(
                                          width: 6,
                                          height: 6,
                                          decoration: BoxDecoration(
                                            color: a7.brand,
                                            shape: BoxShape.circle,
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                  const SizedBox(height: 3),
                                  Text(
                                    n.sub,
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: a7.t3,
                                      fontFamily: 'Inter',
                                      height: 1.45,
                                    ),
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    n.time,
                                    style: TextStyle(
                                      fontSize: 10,
                                      color: a7.t4,
                                      fontFamily: 'Inter',
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }

  static ViewKey _viewOf(String s) {
    switch (s) {
      case 'insights':
        return ViewKey.insights;
      case 'sync':
        return ViewKey.sync;
      case 'tasks':
        return ViewKey.tasks;
      case 'tools':
        return ViewKey.tools;
      case 'settings':
        return ViewKey.settings;
      default:
        return ViewKey.browse;
    }
  }
}
