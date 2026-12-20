import 'android_budget_and_diagnostics_test.dart' as budgets;
import 'android_network_start_failure_test.dart' as dns;
import 'android_request_and_session_regression_test.dart' as net;

void main() {
  dns.main();
  net.main();
  budgets.main();
}
