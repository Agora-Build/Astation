import 'dart:async';

import 'package:flutter/material.dart';

import 'adaptive.dart';
import 'chat.dart';
import 'controller.dart';
import 'gateway.dart';
import 'keyboard.dart';
import 'session.dart';
import 'session_page.dart';
import 'talk.dart';
import 'theme.dart';
import 'welcome.dart';
import 'workspace.dart';

class AstationApp extends StatefulWidget {
  const AstationApp({super.key, required this.gateway});
  final AstationGateway gateway;
  @override
  State<AstationApp> createState() => _AstationAppState();
}

class _AstationAppState extends State<AstationApp> with WidgetsBindingObserver {
  late final controller = WorkspaceController(widget.gateway);
  late final Future<void> _started;
  final _navigator = GlobalKey<NavigatorState>();
  // In front if the app already is at start; otherwise unknown until the
  // first change, which then applies.
  bool? _away;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      _away = false;
    }
    _started = controller.start();
    // The link that started the app on Android. An iPhone hands it over later.
    unawaited(
      _openLink(WidgetsBinding.instance.platformDispatcher.defaultRouteName),
    );
  }

  @override
  Future<bool> didPushRouteInformation(RouteInformation route) async {
    unawaited(_openLink('${route.uri}'));
    return true;
  }

  /// "Open in Astation" on the page of a session, which needs no account. It
  /// only fills in the form.
  Future<void> _openLink(String link) async {
    if (OpenSession.tokenIn(link) == null) return;
    await _started;
    final context = _navigator.currentContext;
    if (context == null || !context.mounted) return;
    await joinSession(context, controller, link);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      // By then the field that had the keyboard before has it again.
      WidgetsBinding.instance.addPostFrameCallback((_) => closeStrayKeyboard());
    }
    // A system prompt over the app, such as the device credential or Face ID,
    // only makes it inactive. That isn't leaving, so coming back from it
    // doesn't reconnect a host, which would ask again after a cancel.
    if (state == AppLifecycleState.inactive) return;
    final away = state != AppLifecycleState.resumed;
    if (away == _away) return;
    _away = away;
    unawaited(controller.setForeground(!away));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Astation',
    navigatorKey: _navigator,
    debugShowCheckedModeBanner: false,
    theme: astationTheme(),
    builder: (_, child) =>
        AnnotatedRegion(value: astationSystemBars, child: child!),
    home: ListenableBuilder(
      listenable: controller,
      builder: (context, _) => PopScope(
        canPop: controller.selected == null,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) controller.closeConversation();
        },
        child: Scaffold(
          resizeToAvoidBottomInset: false,
          body: DecoratedBox(
            decoration: const BoxDecoration(
              gradient: RadialGradient(
                center: Alignment(.8, 0),
                radius: 1.2,
                colors: [Color(0xFFF0F3E9), AppColors.paper],
              ),
            ),
            child: Column(
              children: [
                if (controller.error != null)
                  SafeArea(
                    bottom: false,
                    child: MaterialBanner(
                      backgroundColor: AppColors.sage,
                      content: Text(
                        controller.error!,
                        style: const TextStyle(fontSize: 12, height: 1.5),
                      ),
                      actions: [
                        TextButton(
                          onPressed: controller.clearError,
                          child: const Text('Dismiss'),
                        ),
                      ],
                    ),
                  ),
                Expanded(
                  // The banner above already keeps clear of the status bar.
                  child: MediaQuery.removePadding(
                    context: context,
                    removeTop: controller.error != null,
                    child: controller.loading
                        ? const Center(child: CircularProgressIndicator())
                        : controller.snapshot?.account == null
                        ? Column(
                            children: [
                              // A guest's session goes on without an account.
                              SafeArea(
                                bottom: false,
                                child: TalkPill(controller),
                              ),
                              Expanded(
                                child: MediaQuery.removePadding(
                                  context: context,
                                  removeTop: true,
                                  child: WelcomeScreen(controller: controller),
                                ),
                              ),
                            ],
                          )
                        : SafeArea(
                            // The tab bar and the chat colour the bottom.
                            bottom: false,
                            child: AdaptiveWorkspace(
                              hasSelection: controller.selected != null,
                              master: WorkspaceMaster(controller: controller),
                              detail: controller.selected == null
                                  ? const EmptyConversation()
                                  : ConversationPane(
                                      key: ValueKey(controller.selected),
                                      controller: controller,
                                      target: controller.selected!,
                                    ),
                            ),
                          ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}
