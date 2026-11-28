import 'sales_api.dart';

/// A member who can be named as responsible or assigned an activity.
class CompanyPerson {
  const CompanyPerson({
    required this.id,
    required this.username,
    this.role = '',
  });

  final String id;
  final String username;
  final String role;

  static CompanyPerson fromJson(Map<String, dynamic> json) => CompanyPerson(
    id: '${json['id'] ?? ''}',
    username: '${json['username'] ?? ''}',
    role: '${json['role'] ?? ''}',
  );
}

/// Notes, follow-up activities, and history for one record. The server checks
/// that the member can see the record before returning any of them.
class RecordApi {
  RecordApi(this.sales);

  final SalesApi sales;

  String _record(String companyId, String kind, String id) =>
      'companies/$companyId/records/$kind/$id';

  Future<List<Map<String, dynamic>>> notes(
    String token,
    String companyId,
    String kind,
    String id,
  ) async {
    final json = await sales.get(
      token,
      '${_record(companyId, kind, id)}/notes',
    );
    return _rows(json['notes']);
  }

  Future<Map<String, dynamic>> addNote(
    String token,
    String companyId,
    String kind,
    String id,
    String body,
  ) {
    return sales.command(token, companyId, 'records/$kind/$id/notes', {
      'body': body,
    });
  }

  Future<List<Map<String, dynamic>>> activities(
    String token,
    String companyId,
    String kind,
    String id,
  ) async {
    final json = await sales.get(
      token,
      '${_record(companyId, kind, id)}/activities',
    );
    return _rows(json['activities']);
  }

  Future<Map<String, dynamic>> addActivity(
    String token,
    String companyId,
    String kind,
    String id, {
    required String summary,
    required String dueDate,
    String note = '',
    String? assignedTo,
  }) {
    return sales.command(token, companyId, 'records/$kind/$id/activities', {
      'summary': summary,
      'due_date': dueDate,
      'note': note,
      'assigned_to': assignedTo,
    });
  }

  Future<Map<String, dynamic>> finishActivity(
    String token,
    String companyId,
    String activityId, {
    bool cancel = false,
  }) {
    return sales.command(
      token,
      companyId,
      'activities/$activityId/${cancel ? 'cancel' : 'done'}',
      const {},
    );
  }

  /// Open activities assigned to the signed-in member in this company.
  Future<List<Map<String, dynamic>>> myActivities(
    String token,
    String companyId, {
    String assigned = 'me',
    String state = 'open',
  }) async {
    final json = await sales.get(
      token,
      'companies/$companyId/activities?assigned=$assigned&state=$state',
    );
    return _rows(json['activities']);
  }

  Future<List<Map<String, dynamic>>> history(
    String token,
    String companyId,
    String kind,
    String id,
  ) async {
    final json = await sales.get(
      token,
      '${_record(companyId, kind, id)}/history',
    );
    return _rows(json['events']);
  }

  Future<List<CompanyPerson>> people(String token, String companyId) async {
    final json = await sales.get(token, 'companies/$companyId/people');
    return [
      for (final row in _rows(json['people'])) CompanyPerson.fromJson(row),
    ];
  }

  static List<Map<String, dynamic>> _rows(Object? value) => [
    if (value is List)
      for (final row in value)
        if (row is Map<String, dynamic>) row,
  ];
}
