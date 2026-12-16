import 'package:flutter/material.dart';

import 'package:dim_flutter/dim_flutter.dart';

import 'views/meeting/call_controller.dart';
import 'views/setting/account.dart';
import 'views/chats.dart';
import 'views/customizer.dart';
import 'views/contacts.dart';
import 'views/services.dart';


void changeRootPage(BuildContext context, WidgetBuilder builder) {
  // prevent returning to the previous page
  Navigator.of(context).pushAndRemoveUntil(
    MaterialPageRoute(builder: builder), (route) => false,
  );
  // // Navigator.pop(...)
  // closePage(context);
  // // showCupertinoDialog(...)
  // showPage(
  //   context: context,
  //   builder: builder,
  // );
}

void changeToMainPage(BuildContext context) =>
    changeRootPage(context, (context) => const _MainPage());


class _MainPage extends StatefulWidget {
  const _MainPage();

  @override
  State<_MainPage> createState() => _MainPageState();
}

class _MainPageState extends State<_MainPage> with WidgetsBindingObserver, Logging {

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) => _systemCheck(context));
    // Construct the calling controller eagerly: it observes the inbound
    // VoMP signaling, so it must exist before the first call (in or out)
    // is made - lazy construction inside the call window would be too
    // late for both.
    CallController();
  }

  Future<void> _systemCheck(BuildContext context) async {
    await Future.delayed(const Duration(milliseconds: 200));
    if (context.mounted) {
      // system check
      await _SystemChecker().check(context);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    logInfo('[magpie] didChangeAppLifecycleState: state=$state');
    GlobalVariable shared = GlobalVariable();
    shared.terminal.onAppLifecycleStateChanged(state);
    if (state == AppLifecycleState.resumed) {
      // the bridge sessions / NAT mappings likely died while backgrounded
      // (the tick is frozen with the timers): resume() checks whether
      // every bridge went silent and rebinds the socket if so
      MagpieClient.instance.resume();
    }
  }

  @override
  void didChangePlatformBrightness() {
    super.didChangePlatformBrightness();
    forceAppUpdate();
  }

  @override
  Widget build(BuildContext context) => DefaultTabController(
    length: 4,
    initialIndex: AppSettings().getValue('tab_index') ?? 0,
    child: Scaffold(
      body: const TabBarView(
        children: [
          ChatHistoryPage(),
          ContactListPage(),
          ServiceListPage(),
          SettingsPage(),
        ],
      ),
      bottomNavigationBar: SafeArea(
        top: false,
        // keep the tab bar above the system navigation bar
        child: TabBar(
          labelColor: Styles.colors.activeTabColor,
          // unselectedLabelColor: Styles.colors.tabColor,
          tabs: [
            ChatHistoryPage.tab(),
            ContactListPage.tab(),
            ServiceListPage.tab(),
            SettingsPage.tab(),
          ],
          onTap: (index) => AppSettings().setValue('tab_index', index),
        ),
      ),
    ),
  );

// @override
// Widget build(BuildContext context) => CupertinoTabScaffold(
//   backgroundColor: Styles.colors.scaffoldBackgroundColor,
//   tabBar: CupertinoTabBar(
//     backgroundColor: Styles.colors.appBarBackgroundColor,
//     items: [
//       ChatHistoryPage.barItem(),
//       ContactListPage.barItem(),
//       ServiceListPage.barItem(),
//       SettingsPage.barItem(),
//     ],
//   ),
//   tabBuilder: (context, index) {
//     Widget page;
//     if (index == 0) {
//       page = const ChatHistoryPage();
//     } else if (index == 1) {
//       page = const ContactListPage();
//     } else if (index == 2) {
//       page = const ServiceListPage();
//     } else {
//       page = const SettingsPage();
//     }
//     return CupertinoTabView(
//       builder: (context) {
//         return page;
//       },
//     );
//   },
//   controller: CupertinoTabController(initialIndex: 2),
// );

}


class _SystemChecker with Logging {
  factory _SystemChecker() => _instance;
  static final _SystemChecker _instance = _SystemChecker._internal();
  _SystemChecker._internal();

  bool _checked = false;

  Future<bool> check(BuildContext context) async {
    if (_checked) {
      logWarning('system checked');
      return false;
    } else {
      _checked = true;
    }
    // wait a while
    await Future.delayed(const Duration(seconds: 5));
    logWarning('system checking');
    //
    //  1. test speeds for all stations
    //
    logWarning('check station speeds');
    StationSpeeder speeder = StationSpeeder();
    await speeder.reload();
    await speeder.testAll();
    //
    //  2. checking for upgrade
    //
    if (context.mounted) {
      logWarning('check app update');
      NewestManager().checkUpdate(context);
    }
    //
    //  3. checking for avatar
    //
    var pnf = await _getAvatar();
    if (pnf != null) {
      logInfo('current user avatar: $pnf');
    } else if (context.mounted) {
      Alert.confirm(context, 'Pick Image',
        'Please choose your avatar'.tr,
        okAction: () => AccountPage.open(context),
      );
    }
    return true;
  }

}

Future<TransportableFile?> _getAvatar() async {
  GlobalVariable shared = GlobalVariable();
  User? user = await shared.facebook.currentUser;
  assert(user != null, 'current user not found');
  List<Document>? docs = await user?.documents;
  if (docs == null || docs.isEmpty) {
    assert(false, 'failed to get documents: $user');
    return null;
  }
  Visa? visa = DocumentUtils.lastVisa(docs);
  assert(visa != null, 'visa not found: $user');
  return visa?.avatar;
}
