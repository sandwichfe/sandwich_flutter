// Emby 桌面端模型保留服务端字段含义，避免页面层重复解析 JSON。
class EmbyPcItem {
  final String id;
  final String name;

  // 排序名用于人物页摘要，缺失时由页面自动隐藏。
  final String sortName;
  final String type;
  final String overview;
  final String? role;
  final int? productionYear;
  final double? communityRating;
  final int runTimeTicks;
  final String officialRating;
  final int? childCount;
  final int? width;
  final int? height;

  // 分片影片：同一部影片被切成多个文件时，服务端在详情与兄弟列表里给出序号与总数。
  final int? partIndex;
  final int? partCount;

  // 兄弟列表里标记当前条目，用于高亮并禁用点击。
  final bool isCurrent;
  final String path;
  final String premiereDate;
  final String dateCreated;

  // 人物详情专用：出生年月日、性别、罩杯（Emby 协议外的扩展字段）。
  final String birthDate;
  final String gender;
  final String cupSize;

  // AV 女优档案站补全的字段：身高、三围、别名（同样属于扩展字段）。
  final String bodyHeight;
  final String measurements;
  final List<String> aliases;

  // 上次播放时间来自用户数据，只在服务端返回该字段时展示。
  final String lastPlayedDate;
  final bool isFavorite;
  final bool played;
  final int playbackPositionTicks;
  final List<String> genres;
  final List<String> tags;
  final List<EmbyPcNamedItem> studios;
  final List<EmbyPcPerson> people;
  final List<EmbyPcMediaSource> mediaSources;
  final List<EmbyPcChapter> chapters;

  // 外部编号和链接来自人物详情接口，也保留在通用条目模型中统一解析。
  final Map<String, String> providerIds;
  final List<EmbyPcExternalUrl> externalUrls;
  final Map<String, dynamic> imageTags;
  final String primaryImageTag;
  final List<String> backdropImageTags;
  final List<String> screenshotImageTags;

  const EmbyPcItem({
    required this.id,
    required this.name,
    this.sortName = '',
    this.type = '',
    this.overview = '',
    this.role,
    this.productionYear,
    this.communityRating,
    this.runTimeTicks = 0,
    this.officialRating = '',
    this.childCount,
    this.width,
    this.height,
    this.partIndex,
    this.partCount,
    this.isCurrent = false,
    this.path = '',
    this.premiereDate = '',
    this.dateCreated = '',
    this.birthDate = '',
    this.gender = '',
    this.cupSize = '',
    this.bodyHeight = '',
    this.measurements = '',
    this.aliases = const [],
    this.lastPlayedDate = '',
    this.isFavorite = false,
    this.played = false,
    this.playbackPositionTicks = 0,
    this.genres = const [],
    this.tags = const [],
    this.studios = const [],
    this.people = const [],
    this.mediaSources = const [],
    this.chapters = const [],
    this.providerIds = const {},
    this.externalUrls = const [],
    this.imageTags = const {},
    this.primaryImageTag = '',
    this.backdropImageTags = const [],
    this.screenshotImageTags = const [],
  });

  factory EmbyPcItem.fromJson(Map<String, dynamic> json) {
    final userData = _map(json['UserData']);
    return EmbyPcItem(
      id: _text(json['Id']),
      name: _text(json['Name']),
      sortName: _text(json['SortName']),
      type: _text(json['Type']),
      overview: _text(json['Overview']),
      role: json['Role']?.toString(),
      productionYear: _integerOrNull(json['ProductionYear']),
      communityRating: _doubleOrNull(json['CommunityRating']),
      runTimeTicks: _integer(json['RunTimeTicks']),
      officialRating: _text(json['OfficialRating']),
      childCount: _integerOrNull(json['ChildCount']),
      width: _integerOrNull(json['Width']),
      height: _integerOrNull(json['Height']),
      partIndex: _integerOrNull(json['PartIndex']),
      partCount: _integerOrNull(json['PartCount']),
      isCurrent: json['IsCurrent'] == true,
      path: _text(json['Path']),
      premiereDate: _text(json['PremiereDate']),
      dateCreated: _text(json['DateCreated']),
      birthDate: _text(json['BirthDate']),
      gender: _text(json['Gender']),
      cupSize: _text(json['CupSize']),
      bodyHeight: _text(json['BodyHeight']),
      measurements: _text(json['Measurements']),
      aliases: _strings(json['Aliases']),
      lastPlayedDate: _text(userData['LastPlayedDate']),
      isFavorite: userData['IsFavorite'] == true,
      played: userData['Played'] == true,
      playbackPositionTicks: _integer(userData['PlaybackPositionTicks']),
      genres: _strings(json['Genres']),
      tags: _strings(json['Tags']),
      studios: _maps(json['Studios']).map(EmbyPcNamedItem.fromJson).toList(),
      people: _maps(json['People']).map(EmbyPcPerson.fromJson).toList(),
      mediaSources: _maps(
        json['MediaSources'],
      ).map(EmbyPcMediaSource.fromJson).toList(),
      chapters: _maps(json['Chapters']).map(EmbyPcChapter.fromJson).toList(),
      providerIds: _stringMap(json['ProviderIds']),
      externalUrls: _maps(
        json['ExternalUrls'],
      ).map(EmbyPcExternalUrl.fromJson).toList(),
      imageTags: _map(json['ImageTags']),
      primaryImageTag: _text(json['PrimaryImageTag']),
      backdropImageTags: _strings(json['BackdropImageTags']),
      screenshotImageTags: _strings(json['ScreenshotImageTags']),
    );
  }

  // 详情页切换媒体版本时复用同一条目，只替换服务端返回的版本字段。
  // played 用于标记已看后立即更新列表角标与续播按钮，无需整页重拉。
  EmbyPcItem copyWith({
    bool? isFavorite,
    bool? played,
    int? playbackPositionTicks,
    List<EmbyPcMediaSource>? mediaSources,
    int? runTimeTicks,
    int? width,
    int? height,
  }) => EmbyPcItem(
    id: id,
    name: name,
    sortName: sortName,
    type: type,
    overview: overview,
    role: role,
    productionYear: productionYear,
    communityRating: communityRating,
    runTimeTicks: runTimeTicks ?? this.runTimeTicks,
    officialRating: officialRating,
    childCount: childCount,
    width: width ?? this.width,
    height: height ?? this.height,
    partIndex: partIndex,
    partCount: partCount,
    isCurrent: isCurrent,
    path: path,
    premiereDate: premiereDate,
    dateCreated: dateCreated,
    birthDate: birthDate,
    gender: gender,
    cupSize: cupSize,
    bodyHeight: bodyHeight,
    measurements: measurements,
    aliases: aliases,
    lastPlayedDate: lastPlayedDate,
    isFavorite: isFavorite ?? this.isFavorite,
    played: played ?? this.played,
    playbackPositionTicks:
        playbackPositionTicks ?? this.playbackPositionTicks,
    genres: genres,
    tags: tags,
    studios: studios,
    people: people,
    mediaSources: mediaSources ?? this.mediaSources,
    chapters: chapters,
    providerIds: providerIds,
    externalUrls: externalUrls,
    imageTags: imageTags,
    primaryImageTag: primaryImageTag,
    backdropImageTags: backdropImageTags,
    screenshotImageTags: screenshotImageTags,
  );

  bool get hasPrimaryImage =>
      primaryImageTag.isNotEmpty || imageTags['Primary'] != null;

  bool get hasBackdropImage => backdropImageTags.isNotEmpty;

  Duration get duration => Duration(microseconds: runTimeTicks ~/ 10);

  String get runtimeLabel {
    if (runTimeTicks <= 0) return '';
    final minutes = duration.inMinutes;
    final hours = minutes ~/ 60;
    return hours > 0 ? '${hours}h ${minutes % 60}m' : '${minutes}m';
  }

  // Emby 通常返回 UTC ISO 时间，展示前转换为设备本地时间。
  String get lastPlayedLabel {
    final parsed = DateTime.tryParse(lastPlayedDate);
    if (parsed == null) return '';
    final local = parsed.toLocal();
    String twoDigits(int value) => value.toString().padLeft(2, '0');
    return '上次播放 ${local.year}-${twoDigits(local.month)}-'
        '${twoDigits(local.day)} ${twoDigits(local.hour)}:'
        '${twoDigits(local.minute)}';
  }
}

// 图像管理弹窗只保留渲染和删除操作需要的字段。
class EmbyPcImageInfo {
  final String type;
  final int index;
  final String fileName;
  final int? width;
  final int? height;

  const EmbyPcImageInfo({
    required this.type,
    required this.index,
    this.fileName = '',
    this.width,
    this.height,
  });

  factory EmbyPcImageInfo.fromJson(Map<String, dynamic> json) =>
      EmbyPcImageInfo(
        type: _text(json['ImageType']),
        index: _integer(json['ImageIndex']),
        fileName: _text(json['Filename']),
        width: _integerOrNull(json['Width']),
        height: _integerOrNull(json['Height']),
      );

  String get dimensions =>
      width == null || height == null ? '' : '${width}x$height';
}

// 生成封面接口的返回：实际取帧位置与各类图片的 tag。
class EmbyPcArtworkGeneration {
  final int positionTicks;
  final bool sniffed;
  final Map<String, String> tags;

  const EmbyPcArtworkGeneration({
    this.positionTicks = 0,
    this.sniffed = false,
    this.tags = const {},
  });

  factory EmbyPcArtworkGeneration.fromJson(Map<String, dynamic> json) {
    final tags = <String, String>{};
    final raw = json['Tags'];
    if (raw is Map) {
      raw.forEach((key, value) {
        if (value != null) tags[key.toString()] = value.toString();
      });
    }
    return EmbyPcArtworkGeneration(
      positionTicks: _integer(json['PositionTicks']),
      sniffed: json['Sniffed'] == true,
      tags: tags,
    );
  }
}

// Emby 外部链接保留名称和地址，页面可在名称缺失时使用 URL 兜底显示。
class EmbyPcExternalUrl {
  final String name;
  final String url;

  const EmbyPcExternalUrl({this.name = '', this.url = ''});

  factory EmbyPcExternalUrl.fromJson(Map<String, dynamic> json) =>
      EmbyPcExternalUrl(name: _text(json['Name']), url: _text(json['Url']));
}

class EmbyPcPerson {
  final String id;
  final String name;
  final String role;
  final String type;

  // 人物图片标签用于在演职人员卡片中判断是否请求头像。
  final String primaryImageTag;
  final Map<String, dynamic> imageTags;

  const EmbyPcPerson({
    required this.id,
    required this.name,
    this.role = '',
    this.type = '',
    this.primaryImageTag = '',
    this.imageTags = const {},
  });

  factory EmbyPcPerson.fromJson(Map<String, dynamic> json) => EmbyPcPerson(
    id: _text(json['Id']),
    name: _text(json['Name']),
    role: _text(json['Role']),
    type: _text(json['Type']),
    primaryImageTag: _text(json['PrimaryImageTag']),
    imageTags: _map(json['ImageTags']),
  );

  bool get hasPrimaryImage =>
      primaryImageTag.isNotEmpty || imageTags['Primary'] != null;
}

class EmbyPcNamedItem {
  final String id;
  final String name;

  const EmbyPcNamedItem({required this.id, required this.name});

  factory EmbyPcNamedItem.fromJson(Map<String, dynamic> json) =>
      EmbyPcNamedItem(id: _text(json['Id']), name: _text(json['Name']));
}

class EmbyPcChapter {
  final String name;
  final int startPositionTicks;
  final int index;
  final String imageTag;

  const EmbyPcChapter({
    required this.name,
    required this.startPositionTicks,
    required this.index,
    this.imageTag = '',
  });

  factory EmbyPcChapter.fromJson(Map<String, dynamic> json) => EmbyPcChapter(
    name: _text(json['Name']),
    startPositionTicks: _integer(json['StartPositionTicks']),
    index: _integer(json['ChapterIndex']),
    imageTag: _text(json['ImageTag']),
  );
}

class EmbyPcMediaSource {
  final String id;
  // 版本源的名称、类型和关联条目用于详情页区分多个版本。
  final String name;
  final String type;
  final String itemId;
  final String path;
  final String container;
  final int size;
  final int bitrate;
  final int runTimeTicks;
  final List<EmbyPcMediaStream> streams;

  const EmbyPcMediaSource({
    required this.id,
    this.name = '',
    this.type = '',
    this.itemId = '',
    this.path = '',
    this.container = '',
    this.size = 0,
    this.bitrate = 0,
    this.runTimeTicks = 0,
    this.streams = const [],
  });

  factory EmbyPcMediaSource.fromJson(Map<String, dynamic> json) =>
      EmbyPcMediaSource(
        id: _text(json['Id']),
        name: _text(json['Name']),
        type: _text(json['Type']),
        itemId: _text(json['ItemId']),
        path: _text(json['Path']),
        container: _text(json['Container']),
        size: _integer(json['Size']),
        bitrate: _integer(json['Bitrate']),
        runTimeTicks: _integer(json['RunTimeTicks']),
        streams: _maps(
          json['MediaStreams'],
        ).map(EmbyPcMediaStream.fromJson).toList(),
      );
}

class EmbyPcMediaStream {
  final String type;
  final String title;
  final String codec;
  final String language;
  // 流序号：外挂字幕下载地址按它定位，内嵌流也保留原值。
  final int index;
  final bool isExternal;
  final bool isTextSubtitleStream;

  // 保留 Emby 返回的流详情字段，供视频与音频信息卡片逐项展示。
  final String codecTag;
  final String profile;
  final int? level;
  final int? width;
  final int? height;
  final String aspectRatio;
  final bool? isInterlaced;
  final double? averageFrameRate;
  final double? realFrameRate;
  final int? bitrate;
  final int? bitDepth;
  final String pixelFormat;
  final int? refFrames;
  final String colorPrimaries;
  final String colorSpace;
  final String colorTransfer;
  final String channelLayout;
  final int? channels;
  final int? sampleRate;
  final bool? isDefault;

  const EmbyPcMediaStream({
    required this.type,
    required this.title,
    required this.codec,
    required this.language,
    this.index = 0,
    this.isExternal = false,
    this.isTextSubtitleStream = false,
    this.codecTag = '',
    this.profile = '',
    this.level,
    this.width,
    this.height,
    this.aspectRatio = '',
    this.isInterlaced,
    this.averageFrameRate,
    this.realFrameRate,
    this.bitrate,
    this.bitDepth,
    this.pixelFormat = '',
    this.refFrames,
    this.colorPrimaries = '',
    this.colorSpace = '',
    this.colorTransfer = '',
    this.channelLayout = '',
    this.channels,
    this.sampleRate,
    this.isDefault,
  });

  factory EmbyPcMediaStream.fromJson(Map<String, dynamic> json) =>
      EmbyPcMediaStream(
        type: _text(json['Type']),
        title: _text(json['DisplayTitle']).isNotEmpty
            ? _text(json['DisplayTitle'])
            : _text(json['Title']),
        codec: _text(json['Codec']),
        language: _text(json['Language']),
        index: _integer(json['Index']),
        isExternal: json['IsExternal'] == true,
        isTextSubtitleStream: json['IsTextSubtitleStream'] == true,
        codecTag: _text(json['CodecTag']),
        profile: _text(json['Profile']),
        level: _integerOrNull(json['Level']),
        width: _integerOrNull(json['Width']),
        height: _integerOrNull(json['Height']),
        aspectRatio: _text(json['AspectRatio']),
        isInterlaced: _booleanOrNull(json['IsInterlaced']),
        averageFrameRate: _doubleOrNull(json['AverageFrameRate']),
        realFrameRate: _doubleOrNull(json['RealFrameRate']),
        bitrate: _integerOrNull(json['BitRate']),
        bitDepth: _integerOrNull(json['BitDepth']),
        pixelFormat: _text(json['PixelFormat']),
        refFrames: _integerOrNull(json['RefFrames']),
        colorPrimaries: _text(json['ColorPrimaries']),
        colorSpace: _text(json['ColorSpace']),
        colorTransfer: _text(json['ColorTransfer']),
        channelLayout: _text(json['ChannelLayout']),
        channels: _integerOrNull(json['Channels']),
        sampleRate: _integerOrNull(json['SampleRate']),
        isDefault: _booleanOrNull(json['IsDefault']),
      );
}

class EmbyPcPage {
  final List<EmbyPcItem> items;
  final int total;

  const EmbyPcPage({required this.items, required this.total});

  factory EmbyPcPage.fromJson(Map<String, dynamic> json) {
    final items = _maps(json['Items']).map(EmbyPcItem.fromJson).toList();
    return EmbyPcPage(
      items: items,
      total: _integerOrNull(json['TotalRecordCount']) ?? items.length,
    );
  }
}

// 分片组管理视图：一组 = 同一部影片被切成的多个物理文件。
class EmbyPcPartGroup {
  final String groupKey;
  final String libraryId;
  final String libraryName;
  final String name;
  final int partCount;
  final List<EmbyPcPartMember> parts;

  const EmbyPcPartGroup({
    required this.groupKey,
    this.libraryId = '',
    this.libraryName = '',
    this.name = '',
    this.partCount = 0,
    this.parts = const [],
  });

  factory EmbyPcPartGroup.fromJson(Map<String, dynamic> json) => EmbyPcPartGroup(
    groupKey: _text(json['GroupKey']),
    libraryId: _text(json['LibraryId']),
    libraryName: _text(json['LibraryName']),
    name: _text(json['Name']),
    partCount: _integer(json['PartCount']),
    parts: _maps(json['Parts']).map(EmbyPcPartMember.fromJson).toList(),
  );
}

// 组内一个物理文件：只保留核对与跳转详情需要的字段。
class EmbyPcPartMember {
  final String id;
  final String name;
  final int partIndex;
  final int runTimeTicks;
  final String path;
  final String primaryImageTag;

  const EmbyPcPartMember({
    required this.id,
    this.name = '',
    this.partIndex = 0,
    this.runTimeTicks = 0,
    this.path = '',
    this.primaryImageTag = '',
  });

  factory EmbyPcPartMember.fromJson(Map<String, dynamic> json) =>
      EmbyPcPartMember(
        id: _text(json['Id']),
        name: _text(json['Name']),
        partIndex: _integer(json['PartIndex']),
        runTimeTicks: _integer(json['RunTimeTicks']),
        path: _text(json['Path']),
        primaryImageTag: _text(json['PrimaryImageTag']),
      );
}

// 分片组列表的响应：Groups 与分页总数分开，便于显示"共 N 组"。
class EmbyPcPartGroupPage {
  final List<EmbyPcPartGroup> groups;
  final int total;

  const EmbyPcPartGroupPage({required this.groups, required this.total});

  factory EmbyPcPartGroupPage.fromJson(Map<String, dynamic> json) {
    final groups = _maps(json['Groups']).map(EmbyPcPartGroup.fromJson).toList();
    return EmbyPcPartGroupPage(
      groups: groups,
      total: _integerOrNull(json['TotalRecordCount']) ?? groups.length,
    );
  }
}

// 媒体库管理走 VirtualFolders 接口，比 Views 多返回目录列表和条目数。
class EmbyPcVirtualFolder {
  final String id;
  final String name;
  final String collectionType;
  final List<String> locations;
  final int itemCount;

  // true = 优先读目录里的海报/封面，false = 优先读服务端生成的图片。
  final bool preferLocalArtwork;

  const EmbyPcVirtualFolder({
    required this.id,
    required this.name,
    required this.collectionType,
    required this.locations,
    required this.itemCount,
    this.preferLocalArtwork = true,
  });

  factory EmbyPcVirtualFolder.fromJson(Map<String, dynamic> json) =>
      EmbyPcVirtualFolder(
        // ItemId 与 Views 的 Id 是同一个媒体库主键，PUT/DELETE 都用它。
        id: _text(json['ItemId']),
        name: _text(json['Name']),
        collectionType: _text(json['CollectionType']),
        locations: _strings(json['Locations']),
        itemCount: _integer(json['ItemCount']),
        // 老服务端不返回该字段时按"读取目录图"处理。
        preferLocalArtwork: json['PreferLocalArtwork'] != false,
      );
}

// 整库批量生成海报/封面的任务快照，状态值由后端定义：running / completed / canceled。
class EmbyPcArtworkJob {
  final String id;
  final String libraryId;
  final String libraryName;
  final int total;
  final int completed;
  final int failed;
  // generated 是实际落盘的图片张数，一个条目可能同时生成海报和封面。
  final int generated;
  final String status;
  final String currentItem;
  final double progress;
  // 本次任务的取帧比例：0 表示自动嗅探，否则是按片长比例指定的进度点。
  final double positionRatio;
  final List<String> errors;

  const EmbyPcArtworkJob({
    required this.id,
    this.libraryId = '',
    this.libraryName = '',
    this.total = 0,
    this.completed = 0,
    this.failed = 0,
    this.generated = 0,
    this.status = 'running',
    this.currentItem = '',
    this.progress = 0,
    this.positionRatio = 0,
    this.errors = const [],
  });

  bool get isRunning => status == 'running';
  bool get isCompleted => status == 'completed';
  bool get isCanceled => status == 'canceled';
  int get processed => completed + failed;

  factory EmbyPcArtworkJob.fromJson(Map<String, dynamic> json) =>
      EmbyPcArtworkJob(
        id: _text(json['JobId']),
        libraryId: _text(json['LibraryId']),
        libraryName: _text(json['LibraryName']),
        total: _integer(json['Total']),
        completed: _integer(json['Completed']),
        failed: _integer(json['Failed']),
        generated: _integer(json['Generated']),
        status: _text(json['Status']).isEmpty ? 'running' : _text(json['Status']),
        currentItem: _text(json['CurrentItem']),
        progress: (_doubleOrNull(json['Progress']) ?? 0).clamp(0.0, 1.0),
        positionRatio: (_doubleOrNull(json['PositionRatio']) ?? 0).clamp(
          0.0,
          1.0,
        ),
        errors: _strings(json['Errors']),
      );
}

// 缩略图预生成任务快照，状态值由后端定义：running / completed / canceled。
class EmbyPcThumbnailJob {
  final String id;
  final String libraryId;
  final String libraryName;
  final int intervalMs;
  final int width;
  final int total;
  final int completed;
  final int failed;
  final int skipped;
  // 已有缓存直接复用、没有重新抽帧的条目数，与异常跳过分开统计。
  final int reused;
  final String status;
  final String currentItem;
  final double progress;
  final List<String> errors;
  final String startedAt;
  final String finishedAt;
  // 当前条目内 0~1 的抽帧进度，0 表示刚开始或时长未知。
  final double currentItemProgress;
  // 时长统一用秒，由页面格式化成中文时间。
  final int currentItemDurationSeconds;
  final int totalDurationSeconds;
  final int doneDurationSeconds;
  final int estimatedFrames;
  final int generatedFrames;

  const EmbyPcThumbnailJob({
    required this.id,
    required this.libraryId,
    required this.libraryName,
    required this.intervalMs,
    required this.width,
    required this.total,
    required this.completed,
    required this.failed,
    required this.skipped,
    required this.reused,
    required this.status,
    required this.currentItem,
    required this.progress,
    required this.errors,
    required this.startedAt,
    required this.finishedAt,
    required this.currentItemProgress,
    required this.currentItemDurationSeconds,
    required this.totalDurationSeconds,
    required this.doneDurationSeconds,
    required this.estimatedFrames,
    required this.generatedFrames,
  });

  bool get isRunning => status == 'running';

  bool get isCanceled => status == 'canceled';

  int get finishedCount => completed + reused + failed + skipped;

  // 失败与跳过都算已处理，进度条不会因为个别坏文件停在中途。
  double get ratio => progress.clamp(0.0, 1.0);

  String get statusLabel => switch (status) {
    'running' => '生成中',
    'completed' => '已完成',
    'canceled' => '已取消',
    _ => status,
  };

  factory EmbyPcThumbnailJob.fromJson(Map<String, dynamic> json) =>
      EmbyPcThumbnailJob(
        id: _text(json['JobId']),
        libraryId: _text(json['LibraryId']),
        libraryName: _text(json['LibraryName']),
        intervalMs: _integer(json['IntervalMs']),
        width: _integer(json['Width']),
        total: _integer(json['Total']),
        completed: _integer(json['Completed']),
        failed: _integer(json['Failed']),
        skipped: _integer(json['Skipped']),
        reused: _integer(json['Reused']),
        status: _text(json['Status']),
        currentItem: _text(json['CurrentItem']),
        progress: _doubleOrNull(json['Progress']) ?? 0,
        errors: _strings(json['Errors']),
        startedAt: _text(json['StartedAt']),
        finishedAt: _text(json['FinishedAt']),
        currentItemProgress: _doubleOrNull(json['CurrentItemProgress']) ?? 0,
        currentItemDurationSeconds: _integer(
          json['CurrentItemDurationSeconds'],
        ),
        totalDurationSeconds: _integer(json['TotalDurationSeconds']),
        doneDurationSeconds: _integer(json['DoneDurationSeconds']),
        estimatedFrames: _integer(json['EstimatedFrames']),
        generatedFrames: _integer(json['GeneratedFrames']),
      );
}

// 演员刮削任务快照。状态值由后端定义：running / completed / canceled。
// mode 为 all（全部）/ missing（只补缺）/ single（单个演员）。
class EmbyPcPersonScrapeJob {
  final String id;
  final String mode;
  final bool force;
  final int total;
  final int completed;
  final int failed;
  final int skipped;
  // 真正写入了新资料的人数，与「匹配成功但字段已是最新」区分开。
  final int updated;
  // 下载并落盘的图片张数（头像 + 写真）。
  final int images;
  final double progress;
  final String status;
  final String currentItem;
  final List<String> errors;
  final String startedAt;
  final String finishedAt;

  const EmbyPcPersonScrapeJob({
    required this.id,
    required this.mode,
    required this.force,
    required this.total,
    required this.completed,
    required this.failed,
    required this.skipped,
    required this.updated,
    required this.images,
    required this.progress,
    required this.status,
    required this.currentItem,
    required this.errors,
    required this.startedAt,
    required this.finishedAt,
  });

  bool get isRunning => status == 'running';

  bool get isCanceled => status == 'canceled';

  // 失败、跳过都算已处理，进度条不会因为个别人名对不上停在中途。
  int get finishedCount => completed + failed + skipped;

  double get ratio => progress.clamp(0.0, 1.0).toDouble();

  String get scopeLabel => switch (mode) {
    'all' => '全部演员',
    'missing' => '仅缺资料',
    'single' => '单个演员',
    _ => mode,
  };

  String get statusLabel => switch (status) {
    'running' => '刮削中',
    'completed' => '已完成',
    'canceled' => '已取消',
    _ => status,
  };

  factory EmbyPcPersonScrapeJob.fromJson(Map<String, dynamic> json) =>
      EmbyPcPersonScrapeJob(
        id: _text(json['JobId']),
        mode: _text(json['Mode']),
        force: _booleanOrNull(json['Force']) ?? false,
        total: _integer(json['Total']),
        completed: _integer(json['Completed']),
        failed: _integer(json['Failed']),
        skipped: _integer(json['Skipped']),
        updated: _integer(json['Updated']),
        images: _integer(json['Images']),
        progress: (_doubleOrNull(json['Progress']) ?? 0).clamp(0.0, 1.0),
        status: _text(json['Status']),
        currentItem: _text(json['CurrentItem']),
        errors: _strings(json['Errors']),
        startedAt: _text(json['StartedAt']),
        finishedAt: _text(json['FinishedAt']),
      );
}

// GET /PersonScrapeJobs：configured 表示服务端是否配置了 TMDB API Key。
class EmbyPcPersonScrapeJobs {
  final bool configured;
  final List<EmbyPcPersonScrapeJob> jobs;

  const EmbyPcPersonScrapeJobs({
    this.configured = false,
    this.jobs = const [],
  });

  factory EmbyPcPersonScrapeJobs.fromJson(Map<String, dynamic> json) =>
      EmbyPcPersonScrapeJobs(
        configured: _booleanOrNull(json['Configured']) ?? false,
        jobs: (json['Jobs'] is List ? json['Jobs'] as List : const [])
            .whereType<Map>()
            .map(
              (item) => EmbyPcPersonScrapeJob.fromJson(
                item.map((key, value) => MapEntry(key.toString(), value)),
              ),
            )
            .toList(),
      );
}

// GET /Library/ScanStatus 的实时扫描进度（管理员）。
// 服务端字段全为小写驼峰；扫描没跑过时除 failures 外都是默认值。
class EmbyPcScanStatus {
  final bool running;
  final String libraryId;
  final String libraryName;
  final int scanned;
  final int total;
  final String currentPath;
  final List<EmbyPcScanFailure> failures;
  final String startedAt;
  final String finishedAt;

  const EmbyPcScanStatus({
    this.running = false,
    this.libraryId = '',
    this.libraryName = '',
    this.scanned = 0,
    this.total = 0,
    this.currentPath = '',
    this.failures = const [],
    this.startedAt = '',
    this.finishedAt = '',
  });

  // 分母未知（目录还没遍历完）时返回 null，界面显示不确定进度条。
  double? get ratio =>
      total <= 0 ? null : (scanned / total).clamp(0.0, 1.0).toDouble();

  factory EmbyPcScanStatus.fromJson(Map<String, dynamic> json) =>
      EmbyPcScanStatus(
        running: _booleanOrNull(json['running']) ?? false,
        libraryId: _text(json['libraryId']),
        libraryName: _text(json['libraryName']),
        scanned: _integer(json['scanned']),
        total: _integer(json['total']),
        currentPath: _text(json['currentPath']),
        failures: _maps(
          json['failures'],
        ).map(EmbyPcScanFailure.fromJson).toList(),
        startedAt: _text(json['startedAt']),
        finishedAt: _text(json['finishedAt']),
      );
}

class EmbyPcScanFailure {
  final String path;
  final String reason;

  const EmbyPcScanFailure({required this.path, required this.reason});

  factory EmbyPcScanFailure.fromJson(Map<String, dynamic> json) =>
      EmbyPcScanFailure(
        path: _text(json['path']),
        reason: _text(json['reason']),
      );
}

Map<String, dynamic> _map(dynamic value) =>
    value is Map ? Map<String, dynamic>.from(value) : <String, dynamic>{};

// ProviderIds 的值应为字符串，空值在模型层过滤，避免页面重复清洗。
Map<String, String> _stringMap(dynamic value) => {
  for (final entry in _map(value).entries)
    if (_text(entry.value).isNotEmpty) entry.key: _text(entry.value),
};

List<Map<String, dynamic>> _maps(dynamic value) => value is List
    ? value
          .whereType<Map>()
          .map((item) => Map<String, dynamic>.from(item))
          .toList()
    : <Map<String, dynamic>>[];

List<String> _strings(dynamic value) =>
    value is List ? value.map((item) => item.toString()).toList() : const [];

String _text(dynamic value) => value?.toString() ?? '';

int _integer(dynamic value) => _integerOrNull(value) ?? 0;

int? _integerOrNull(dynamic value) =>
    value is num ? value.toInt() : int.tryParse(value?.toString() ?? '');

double? _doubleOrNull(dynamic value) =>
    value is num ? value.toDouble() : double.tryParse(value?.toString() ?? '');

bool? _booleanOrNull(dynamic value) {
  if (value is bool) return value;
  if (value?.toString().toLowerCase() == 'true') return true;
  if (value?.toString().toLowerCase() == 'false') return false;
  return null;
}
