import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:simple_live_core/src/common/core_log.dart';
import 'package:simple_live_core/src/common/http_client.dart';
import 'package:simple_live_core/src/danmaku/douyu_danmaku.dart';
import 'package:simple_live_core/src/interface/live_danmaku.dart';
import 'package:simple_live_core/src/interface/live_site.dart';
import 'package:simple_live_core/src/model/live_anchor_item.dart';
import 'package:simple_live_core/src/model/live_category.dart';
import 'package:simple_live_core/src/model/live_message.dart';
import 'package:simple_live_core/src/model/live_play_url.dart';
import 'package:simple_live_core/src/model/live_room_item.dart';
import 'package:simple_live_core/src/model/live_search_result.dart';
import 'package:simple_live_core/src/model/live_room_detail.dart';
import 'package:simple_live_core/src/model/live_play_quality.dart';
import 'package:simple_live_core/src/model/live_category_result.dart';
import 'package:simple_live_core/src/douyu/douyu_play_parser.dart';
import 'package:simple_live_core/src/scripts/douyu_sign.dart';

class DouyuSite implements LiveSite {
  @override
  String id = "douyu";

  @override
  String name = "斗鱼直播";

  /// 用户从浏览器导入的登录 Cookie（含 dy_did 等），为空则用匿名方式观看
  String cookie = "";

  /// 每个房间一份加密脚本。旧实现是单槽（_crptext/_crpRoomId），
  /// 任意其他房间的 getRoomDetail 都会把它覆盖：播放中的房间随后取不到
  /// 自己的脚本，重签入口条件不成立，静默退回进房时那份旧签名，
  /// 斗鱼以 error=-9 时间戳错误拒签，两条线路同时失败（2026-11-18 13:58 日志实测：
  /// 关注列表刷新把脚本换成了 217331 的，48699 的主动重签随即失败）
  final Map<String, String> _crpTexts = {};

  @override
  LiveDanmaku getDanmaku() => DouyuDanmaku();

  @override
  Future<List<LiveCategory>> getCategores() async {
    List<LiveCategory> categories = [];
    var result = await HttpClient.instance.getJson(
      "https://m.douyu.com/api/cate/list",
    );
    var subCateList = result["data"]["cate2Info"] as List;
    for (var item in result["data"]["cate1Info"]) {
      var cate1Id = item["cate1Id"];
      var cate1Name = item["cate1Name"];
      List<LiveSubCategory> subCategories = [];
      subCateList.where((x) => x["cate1Id"] == cate1Id).forEach((element) {
        subCategories.add(
          LiveSubCategory(
            pic: element["icon"],
            id: element["cate2Id"].toString(),
            parentId: cate1Id.toString(),
            name: element["cate2Name"].toString(),
          ),
        );
      });
      categories.add(
        LiveCategory(
          id: cate1Id.toString(),
          name: cate1Name.toString(),
          children: subCategories,
        ),
      );
    }
    // 根据ID排序
    categories.sort((a, b) => int.parse(a.id).compareTo(int.parse(b.id)));

    return categories;
  }

  @override
  Future<LiveCategoryResult> getCategoryRooms(
    LiveSubCategory category, {
    int page = 1,
  }) async {
    var result = await HttpClient.instance.getJson(
      "https://www.douyu.com/gapi/rkc/directory/mixList/2_${category.id}/$page",
      queryParameters: {},
    );

    var items = <LiveRoomItem>[];
    for (var item in result['data']['rl']) {
      if (item["type"] != 1) {
        continue;
      }
      var roomItem = LiveRoomItem(
        cover: item['rs16'].toString(),
        online: item['ol'],
        roomId: item['rid'].toString(),
        title: item['rn'].toString(),
        userName: item['nn'].toString(),
      );
      items.add(roomItem);
    }
    var hasMore = page < result['data']['pgcnt'];
    return LiveCategoryResult(hasMore: hasMore, items: items);
  }

  @override
  Future<List<LivePlayQuality>> getPlayQualites({
    required LiveRoomDetail detail,
  }) async {
    var data = detail.data.toString();
    data += "&cdn=&rate=-1&ver=Douyu_223061205&iar=1&ive=1&hevc=0&fa=0";
    List<LivePlayQuality> qualities = [];
    var result = await HttpClient.instance.postJson(
      "https://www.douyu.com/lapi/live/getH5Play/${detail.roomId}",
      data: data,
      // 清晰度列表同样要带登录态，否则匿名请求拿不到账号画质档
      header: playHeaders(detail.roomId),
      formUrlEncoded: true,
    );

    if (result["error"] != 0 || result["data"] == null) {
      throw Exception(
          "斗鱼getH5Play失败 error=${result["error"]} msg=${result["msg"]}");
    }
    var cdns = <String>[];
    for (var item in result["data"]["cdnsWithName"]) {
      cdns.add(item["cdn"].toString());
    }

    // 如果cdn以scdn开头，将其放到最后
    cdns.sort((a, b) {
      if (a.startsWith("scdn") && !b.startsWith("scdn")) {
        return 1;
      } else if (!a.startsWith("scdn") && b.startsWith("scdn")) {
        return -1;
      }
      return 0;
    });

    for (var item in result["data"]["multirates"]) {
      qualities.add(
        LivePlayQuality(
          quality: item["name"].toString(),
          data: DouyuPlayData(item["rate"], cdns),
        ),
      );
    }
    return qualities;
  }

  @override
  Future<LivePlayUrl> getPlayUrls({
    required LiveRoomDetail detail,
    required LivePlayQuality quality,
  }) async {
    var args = detail.data.toString();
    final crptext = await _ensureCrpText(detail.roomId);
    if (crptext != null) {
      // 用本房间的加密脚本现签一个全新时间戳，替换可能已陈旧的旧签名串
      try {
        args = DouyuSign.getSign(crptext, detail.roomId,
            dyDid: _extractDyDid());
      } catch (e) {
        CoreLog.error("斗鱼现签失败，退回旧签名串: $e");
      }
    } else {
      // 拿不到脚本只能吃进房时那份旧签名，斗鱼大概率回 -9；
      // 这条分支以前完全静默，日志里只剩「无法读取播放地址」
      CoreLog.error("斗鱼现签：无 room${detail.roomId} 加密脚本，本次只能用旧签名");
    }
    if (args.isEmpty) {
      // detail.data 是签名产物；空值说明本地签名环节出了问题，
      // 这里必须留痕，否则上层只见秒败不见原因（06:47 事故）
      CoreLog.error("斗鱼重签入口：detail.data 为空，无法签名取流");
    }
    var data = quality.data as DouyuPlayData;

    // 并行获取各 CDN 线路的播放地址
    final fetched = await Future.wait(data.cdns.map((cdn) async {
      try {
        return await getPlayUrl(detail.roomId, args, data.rate, cdn);
      } catch (e) {
        CoreLog.error("取流线路 $cdn 失败: $e");
        return "";
      }
    }));
    final lines = <_DouyuLine>[];
    for (var i = 0; i < fetched.length; i++) {
      if (fetched[i].isNotEmpty) {
        lines.add(_DouyuLine(data.cdns[i], fetched[i]));
      }
    }

    // 实测各线路下载速度，从快到慢排序（对齐网页播放器自动选线），线路1=最快
    if (lines.length > 1) {
      final scores = await Future.wait(
          lines.map((l) => _probeSpeedScore(detail.roomId, l.url)));
      if (scores.any((s) => s < 10000)) {
        final order = List<int>.generate(lines.length, (i) => i)
          ..sort((a, b) => scores[a].compareTo(scores[b]));
        final sorted = <_DouyuLine>[for (final i in order) lines[i]];
        lines
          ..clear()
          ..addAll(sorted);
      }
    }

    // 最快线路的地址重新签一次，避免测速连接影响 token 新鲜度
    if (lines.isNotEmpty) {
      try {
        final fresh =
            await getPlayUrl(detail.roomId, args, data.rate, lines.first.cdn);
        if (fresh.isNotEmpty) {
          lines.first = _DouyuLine(lines.first.cdn, fresh);
        }
      } catch (_) {}
    }

    return LivePlayUrl(
      urls: lines.map((l) => l.url).toList(),
      headers: playHeaders(detail.roomId),
    );
  }

  /// 取本房间的加密脚本：缓存优先，缺了现拉一次 homeH5Enc 自愈。
  /// 返回 null 表示确实拿不到（调用方要按旧签名兜底并留痕）
  Future<String?> _ensureCrpText(String roomId) async {
    final cached = _crpTexts[roomId];
    if (cached != null && cached.isNotEmpty) {
      return cached;
    }
    try {
      final text = await HttpClient.instance.getText(
        "https://www.douyu.com/swf_api/homeH5Enc?rids=$roomId",
        queryParameters: {},
        header: playHeaders(roomId),
      );
      final script = json.decode(text)["data"]?["room$roomId"]?.toString();
      if (script != null && script.isNotEmpty) {
        _crpTexts[roomId] = script;
        CoreLog.d("斗鱼现签：补拉 room$roomId 加密脚本成功");
        return script;
      }
      CoreLog.error("斗鱼现签：homeH5Enc 里没有 room$roomId");
    } catch (e) {
      CoreLog.error("斗鱼现签：补拉 homeH5Enc 失败 ${e.toString()}");
    }
    return null;
  }

  static const String kWebUserAgent =
      "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/114.0.0.0 Safari/537.36 Edg/114.0.1823.43";

  /// 播放器拉流需要的请求头。
  /// 斗鱼 CDN 会掐掉不带 referer / 浏览器 UA 的匿名长连接，
  /// 缺这几个头时表现为看几分钟后流被切断。
  Map<String, String> playHeaders(String roomId) {
    return {
      'referer': 'https://www.douyu.com/$roomId',
      'user-agent': kWebUserAgent,
      if (cookie.isNotEmpty) 'cookie': cookie,
    };
  }

  static const int _kProbeBytes = 192 * 1024;

  /// 测速评分：数字越小越快。<10000=可正常拉流；>=10000=慢/失败惩罚值；99999=完全失败
  Future<double> _probeSpeedScore(String roomId, String url) async {
    final cancelToken = CancelToken();
    try {
      return await _probeDownload(roomId, url, cancelToken)
          .timeout(const Duration(seconds: 4), onTimeout: () => 99999);
    } catch (_) {
      return 99999;
    } finally {
      if (!cancelToken.isCancelled) {
        cancelToken.cancel();
      }
    }
  }

  Future<double> _probeDownload(
      String roomId, String url, CancelToken cancelToken) async {
    final sw = Stopwatch()..start();
    var received = 0;
    final response = await HttpClient.instance.dio.get<ResponseBody>(
      url,
      options: Options(
        responseType: ResponseType.stream,
        connectTimeout: const Duration(seconds: 2),
        receiveTimeout: const Duration(seconds: 3),
        headers: playHeaders(roomId),
      ),
      cancelToken: cancelToken,
    );
    await for (final chunk in response.data!.stream) {
      received += chunk.length;
      if (received >= _kProbeBytes || sw.elapsedMilliseconds > 2800) {
        break;
      }
    }
    if (received >= _kProbeBytes) {
      return sw.elapsedMilliseconds.toDouble();
    }
    return 10000 + (1 - received / _kProbeBytes) * 10000;
  }

  Future<String> getPlayUrl(
    String roomId,
    String args,
    int rate,
    String cdn,
  ) async {
    args += "&cdn=$cdn&rate=$rate";
    var result = await HttpClient.instance.postJson(
      "https://www.douyu.com/lapi/live/getH5Play/$roomId",
      data: args,
      header: {
        'referer': 'https://www.douyu.com/$roomId',
        'user-agent':
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/114.0.0.0 Safari/537.36 Edg/114.0.1823.43",
        if (cookie.isNotEmpty) 'cookie': cookie,
      },
      formUrlEncoded: true,
    );

    // 解析逻辑抽到 DouyuPlayParser（纯函数，可离线单测），这里只负责把错误抛出去
    final body = result is Map ? result : null;
    final parseError = DouyuPlayParser.describeError(body);
    if (parseError != null) {
      // 斗鱼限频/风控时 HTTP 仍是 200，必须把 body 里的错误带出去
      throw Exception("斗鱼getH5Play失败 $parseError");
    }
    final playUrl = DouyuPlayParser.parseUrl(body);
    if (playUrl == null) {
      throw Exception("斗鱼getH5Play无流地址");
    }
    return playUrl;
  }

  @override
  Future<LiveCategoryResult> getRecommendRooms({int page = 1}) async {
    var result = await HttpClient.instance.getJson(
      "https://www.douyu.com/japi/weblist/apinc/allpage/6/$page",
      queryParameters: {},
    );

    var items = <LiveRoomItem>[];
    for (var item in result['data']['rl']) {
      if (item["type"] != 1) {
        continue;
      }
      var roomItem = LiveRoomItem(
        cover: item['rs16'].toString(),
        online: item['ol'],
        roomId: item['rid'].toString(),
        title: item['rn'].toString(),
        userName: item['nn'].toString(),
      );
      items.add(roomItem);
    }
    var hasMore = page < result['data']['pgcnt'];
    return LiveCategoryResult(hasMore: hasMore, items: items);
  }

  @override
  Future<LiveRoomDetail> getRoomDetail({required String roomId}) async {
    Map roomInfo = await _getRoomInfo(roomId);

    Map h5RoomInfo = await HttpClient.instance.getJson(
      "https://www.douyu.com/swf_api/h5room/$roomId",
      queryParameters: {},
      header: {
        'referer': 'https://www.douyu.com/$roomId',
        'user-agent':
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/114.0.0.0 Safari/537.36 Edg/114.0.1823.43',
        if (cookie.isNotEmpty) 'cookie': cookie,
      },
    );
    String? showTime = h5RoomInfo["data"]?["show_time"]?.toString();

    var jsEncResult = await HttpClient.instance.getText(
      "https://www.douyu.com/swf_api/homeH5Enc?rids=$roomId",
      queryParameters: {},
      header: {
        'referer': 'https://www.douyu.com/$roomId',
        'user-agent':
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/114.0.0.0 Safari/537.36 Edg/114.0.1823.43",
        if (cookie.isNotEmpty) 'cookie': cookie,
      },
    );
    var crptext = json.decode(jsEncResult)["data"]["room$roomId"].toString();
    // 只登记本房间的脚本，不碰其它房间的（否则会把正在播放的房间挤掉）
    _crpTexts[roomId] = crptext;

    if (showTime != null && showTime.isNotEmpty) {
      try {
        int startTimeStamp = int.parse(showTime);
        int currentTimeStamp = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        int durationInSeconds = currentTimeStamp - startTimeStamp;

        int hours = durationInSeconds ~/ 3600;
        int minutes = (durationInSeconds % 3600) ~/ 60;
        int seconds = durationInSeconds % 60;

        String formattedDuration =
            '${hours.toString().padLeft(2, '0')}:${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
        print('斗鱼直播间 $roomId 开播时长: $formattedDuration');
      } catch (e) {
        print('计算开播时长出错: $e');
      }
    }

    return LiveRoomDetail(
      cover: roomInfo["room_pic"].toString(),
      online: int.tryParse(roomInfo["room_biz_all"]["hot"].toString()) ?? 0,
      roomId: roomInfo["room_id"].toString(),
      title: roomInfo["room_name"].toString(),
      userName: roomInfo["owner_name"].toString(),
      userAvatar: roomInfo["owner_avatar"].toString(),
      introduction: roomInfo["show_details"].toString(),
      notice: "",
      status: roomInfo["show_status"] == 1 && roomInfo["videoLoop"] != 1,
      danmakuData: roomInfo["room_id"].toString(),
      data: DouyuSign.getSign(crptext, roomInfo["room_id"].toString(),
        dyDid: _extractDyDid(),),
      url: "https://www.douyu.com/$roomId",
      isRecord: roomInfo["videoLoop"] == 1,
      showTime: showTime,
    );
  }

  @override
  Future<LiveSearchRoomResult> searchRooms(
    String keyword, {
    int page = 1,
  }) async {
    var did = generateRandomString(32);
    var result = await HttpClient.instance.getJson(
      "https://www.douyu.com/japi/search/api/searchShow",
      queryParameters: {"kw": keyword, "page": page, "pageSize": 20},
      header: {
        'User-Agent':
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/114.0.0.0 Safari/537.36 Edg/114.0.1823.51',
        'referer': 'https://www.douyu.com/search/',
        'Cookie': 'dy_did=$did;acf_did=$did',
      },
    );
    if (result['error'] != 0) {
      throw Exception(result['msg']);
    }
    var items = <LiveRoomItem>[];
    for (var item in result["data"]["relateShow"]) {
      var roomItem = LiveRoomItem(
        roomId: item["rid"].toString(),
        title: item["roomName"].toString(),
        cover: item["roomSrc"].toString(),
        userName: item["nickName"].toString(),
        online: parseHotNum(item["hot"].toString()),
      );
      items.add(roomItem);
    }
    var hasMore = result["data"]["relateShow"].isNotEmpty;
    return LiveSearchRoomResult(hasMore: hasMore, items: items);
  }

  Future<Map> _getRoomInfo(String roomId) async {
    var result = await HttpClient.instance.getJson(
      "https://www.douyu.com/betard/$roomId",
      queryParameters: {},
      header: {
        'referer': 'https://www.douyu.com/$roomId',
        'user-agent':
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/114.0.0.0 Safari/537.36 Edg/114.0.1823.43',
      },
    );
    Map roomInfo;
    if (result is String) {
      roomInfo = json.decode(result)["room"];
    } else {
      roomInfo = result["room"];
    }
    return roomInfo;
  }

  /// 从用户 Cookie 中提取 dy_did；没有则返回 null，由 DouyuSign 回退到默认匿名 did
  String? _extractDyDid() {
    if (cookie.isEmpty) return null;
    final reg = RegExp(r"dy_did=([^;\s]+)");
    final m = reg.firstMatch(cookie);
    return m?.group(1);
  }

  //生成指定长度的16进制随机字符串
  String generateRandomString(int length) {
    var random = Random.secure();
    var values = List<int>.generate(length, (i) => random.nextInt(16));
    StringBuffer stringBuffer = StringBuffer();
    for (var item in values) {
      stringBuffer.write(item.toRadixString(16));
    }
    return stringBuffer.toString();
  }

  @override
  Future<LiveSearchAnchorResult> searchAnchors(
    String keyword, {
    int page = 1,
  }) async {
    var did = generateRandomString(32);
    var result = await HttpClient.instance.getJson(
      "https://www.douyu.com/japi/search/api/searchUser",
      queryParameters: {
        "kw": keyword,
        "page": page,
        "pageSize": 20,
        "filterType": 1,
      },
      header: {
        'User-Agent':
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/114.0.0.0 Safari/537.36 Edg/114.0.1823.51',
        'referer': 'https://www.douyu.com/search/',
        'Cookie': 'dy_did=$did;acf_did=$did',
      },
    );

    var items = <LiveAnchorItem>[];
    for (var item in result["data"]["relateUser"]) {
      var liveStatus =
          (int.tryParse(item["anchorInfo"]["isLive"].toString()) ?? 0) == 1;
      var roomType =
          (int.tryParse(item["anchorInfo"]["roomType"].toString()) ?? 0);
      var roomItem = LiveAnchorItem(
        roomId: item["anchorInfo"]["rid"].toString(),
        avatar: item["anchorInfo"]["avatar"].toString(),
        userName: item["anchorInfo"]["nickName"].toString(),
        liveStatus: liveStatus && roomType == 0,
      );
      items.add(roomItem);
    }
    var hasMore = result["data"]["relateUser"].isNotEmpty;
    return LiveSearchAnchorResult(hasMore: hasMore, items: items);
  }

  @override
  Future<bool> getLiveStatus({required String roomId}) async {
    var roomInfo = await _getRoomInfo(roomId);
    return roomInfo["show_status"] == 1 && roomInfo["videoLoop"] != 1;
  }

  int parseHotNum(String hn) {
    try {
      var num = double.parse(hn.replaceAll("万", ""));
      if (hn.contains("万")) {
        num *= 10000;
      }
      return num.round();
    } catch (_) {
      return -999;
    }
  }

  @override
  Future<List<LiveSuperChatMessage>> getSuperChatMessage({
    required String roomId,
  }) {
    //尚不支持
    return Future.value([]);
  }
}

/// 斗鱼单条线路：CDN 名称 + 已签名的播放地址
class _DouyuLine {
  final String cdn;
  final String url;
  _DouyuLine(this.cdn, this.url);
}

class DouyuPlayData {
  final int rate;
  final List<String> cdns;
  DouyuPlayData(this.rate, this.cdns);
}
