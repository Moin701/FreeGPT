/// Structured representation of an extracted timetable.
///
/// Parsing is strict about structure (entries must be objects, each entry must
/// name a day) but tolerant about missing detail: anything the image does not
/// show stays `null` instead of being invented.
class TimetableData {
  const TimetableData({
    required this.title,
    required this.workingDays,
    required this.timeSlots,
    required this.entries,
    required this.status,
  });

  final String? title;
  final List<String> workingDays;
  final List<TimetableTimeSlot> timeSlots;
  final List<TimetableEntry> entries;
  final TimetableExtractionStatus status;

  factory TimetableData.fromJson(Map<String, dynamic> json) {
    final timetable = _timetableSection(json);

    final rawEntries = timetable['entries'];
    if (rawEntries is! List) {
      throw const FormatException('"entries" must be a JSON array.');
    }

    final entries = <TimetableEntry>[];
    for (var index = 0; index < rawEntries.length; index++) {
      final rawEntry = rawEntries[index];
      if (rawEntry is! Map) {
        throw FormatException('Entry ${index + 1} is not a JSON object.');
      }
      try {
        entries.add(
          TimetableEntry.fromJson(Map<String, dynamic>.from(rawEntry)),
        );
      } on FormatException catch (error) {
        throw FormatException('Entry ${index + 1}: ${error.message}');
      }
    }

    final rawSlots = timetable['time_slots'];
    final timeSlots = <TimetableTimeSlot>[];
    if (rawSlots is List) {
      for (var index = 0; index < rawSlots.length; index++) {
        final rawSlot = rawSlots[index];
        if (rawSlot is! Map) {
          throw FormatException(
            'Time slot ${index + 1} is not a JSON object.',
          );
        }
        try {
          timeSlots.add(
            TimetableTimeSlot.fromJson(Map<String, dynamic>.from(rawSlot)),
          );
        } on FormatException catch (error) {
          throw FormatException('Time slot ${index + 1}: ${error.message}');
        }
      }
    }

    final rawStatus = json['extraction_status'];
    final status = rawStatus is Map
        ? TimetableExtractionStatus.fromJson(
            Map<String, dynamic>.from(rawStatus),
            parsedEntryCount: entries.length,
          )
        : TimetableExtractionStatus(
            success: true,
            totalEntries: entries.length,
            unreadableFields: const [],
            warnings: const [],
          );

    return TimetableData(
      title: _optionalString(timetable['title']),
      workingDays: _stringList(timetable['working_days']),
      timeSlots: timeSlots,
      entries: entries,
      status: status,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'timetable': <String, dynamic>{
      'title': title,
      'working_days': workingDays,
      'time_slots': timeSlots.map((slot) => slot.toJson()).toList(),
      'entries': entries.map((entry) => entry.toJson()).toList(),
    },
    'extraction_status': status.toJson(),
  };
}

class TimetableTimeSlot {
  const TimetableTimeSlot({
    required this.startTime,
    required this.endTime,
    this.label,
  });

  final String startTime;
  final String endTime;
  final String? label;

  factory TimetableTimeSlot.fromJson(Map<String, dynamic> json) {
    return TimetableTimeSlot(
      startTime: _requiredString(json, 'start_time', 'A time slot'),
      endTime: _requiredString(json, 'end_time', 'A time slot'),
      label: _optionalString(json['label']),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'start_time': startTime,
    'end_time': endTime,
    if (label != null) 'label': label,
  };
}

class TimetableEntry {
  const TimetableEntry({
    required this.day,
    required this.startTime,
    required this.endTime,
    required this.subject,
    required this.subjectCode,
    required this.faculty,
    required this.roomNumber,
    required this.classType,
    required this.notes,
  });

  final String day;
  final String? startTime;
  final String? endTime;
  final String? subject;
  final String? subjectCode;
  final String? faculty;
  final String? roomNumber;
  final String? classType;
  final String? notes;

  factory TimetableEntry.fromJson(Map<String, dynamic> json) {
    final day = _requiredString(json, 'day', 'A timetable entry');
    final subject = _optionalString(json['subject']);
    final subjectCode = _optionalString(json['subject_code']);
    final notes = _optionalString(json['notes']);
    // Breaks and lunch periods legitimately have no subject, so an entry is
    // only rejected when it carries no identifying information at all.
    if (subject == null && subjectCode == null && notes == null) {
      throw FormatException(
        'The "$day" entry has no subject, subject_code or notes.',
      );
    }
    return TimetableEntry(
      day: day,
      startTime: _optionalString(json['start_time']),
      endTime: _optionalString(json['end_time']),
      subject: subject,
      subjectCode: subjectCode,
      faculty: _optionalString(json['faculty']),
      roomNumber: _optionalString(json['room_number']),
      classType: _optionalString(json['class_type']),
      notes: notes,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'day': day,
    'start_time': startTime,
    'end_time': endTime,
    'subject': subject,
    'subject_code': subjectCode,
    'faculty': faculty,
    'room_number': roomNumber,
    'class_type': classType,
    'notes': notes,
  };
}

class TimetableExtractionStatus {
  const TimetableExtractionStatus({
    required this.success,
    required this.totalEntries,
    required this.unreadableFields,
    required this.warnings,
  });

  final bool success;
  final int totalEntries;
  final List<String> unreadableFields;
  final List<String> warnings;

  factory TimetableExtractionStatus.fromJson(
    Map<String, dynamic> json, {
    required int parsedEntryCount,
  }) {
    final warnings = _stringList(json['warnings']);
    final declaredTotal = json['total_entries'];
    final declared = declaredTotal is int
        ? declaredTotal
        : int.tryParse('$declaredTotal');

    if (declared != null && declared != parsedEntryCount) {
      warnings.add(
        'The model reported $declared entries but $parsedEntryCount were '
        'parsed successfully.',
      );
    }

    return TimetableExtractionStatus(
      success: json['success'] is bool ? json['success'] as bool : true,
      totalEntries: parsedEntryCount,
      unreadableFields: _stringList(json['unreadable_fields']),
      warnings: warnings,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'success': success,
    'total_entries': totalEntries,
    'unreadable_fields': unreadableFields,
    'warnings': warnings,
  };
}

Map<String, dynamic> _timetableSection(Map<String, dynamic> json) {
  final nested = json['timetable'];
  if (nested is Map) return Map<String, dynamic>.from(nested);
  // Be forgiving with providers that drop the outer wrapper.
  if (json.containsKey('entries')) return json;
  throw const FormatException(
    'The response does not contain a "timetable" object.',
  );
}

String _requiredString(
  Map<String, dynamic> json,
  String key,
  String subject,
) {
  final value = _optionalString(json[key]);
  if (value == null) {
    throw FormatException('$subject is missing a non-empty "$key" value.');
  }
  return value;
}

String? _optionalString(Object? value) {
  if (value == null) return null;
  if (value is String) {
    final trimmed = value.trim();
    if (trimmed.isEmpty || trimmed.toLowerCase() == 'null') return null;
    return trimmed;
  }
  if (value is num || value is bool) return value.toString();
  return null;
}

List<String> _stringList(Object? value) {
  if (value is! List) return <String>[];
  return value
      .map(_optionalString)
      .whereType<String>()
      .toList(growable: true);
}
