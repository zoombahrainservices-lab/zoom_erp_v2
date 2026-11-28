import 'package:flutter_test/flutter_test.dart';
import 'package:zoom_accounting/job_link_section.dart';

void main() {
  test('a project customer matches only that customer id', () {
    const project = {'organization_id': 'customer-a', 'vertical_code': 'EVN'};
    expect(projectCustomerMatches(project, 'customer-a'), isTrue);
    expect(projectCustomerMatches(project, 'customer-b'), isFalse);
    expect(projectCustomerMatches(project, null), isFalse);
    expect(
      projectCustomerMatches(const {'organization_id': null}, 'customer-b'),
      isTrue,
    );
    expect(projectCustomerMatches(null, 'customer-a'), isTrue);
  });

  test('the invoice vertical keeps its own projects and unassigned ones', () {
    expect(
      projectVerticalMatches(const {'vertical_code': 'EVN'}, 'EVN'),
      isTrue,
    );
    expect(
      projectVerticalMatches(const {'vertical_code': 'REA'}, 'EVN'),
      isFalse,
    );
    expect(projectVerticalMatches(const {'vertical_code': null}, 'EVN'), isTrue);
    expect(
      projectVerticalMatches(const {'vertical_code': 'EVN'}, 'ZGC'),
      isFalse,
    );
    expect(projectVerticalMatches(const {'vertical_code': ''}, 'ZGC'), isTrue);
  });
}
