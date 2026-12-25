import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/domain/models/acp_handoff.dart';
import 'package:monkeyssh/domain/models/host_agent_features.dart';
import 'package:monkeyssh/domain/services/acp_handoff_service.dart';

/// Hosts whose agent features are all at their defaults.
class StubHostRepository extends Fake implements HostRepository {
  @override
  Stream<HostAgentFeatures> watchAgentFeatures(int hostId) =>
      Stream.value(const HostAgentFeatures());
}

/// Offers [agents] on every host, or [yoloAgents] to a chat in YOLO mode.
class FixedHandoffAgents implements AcpHandoffAgents {
  /// Creates the list. [yoloAgents] defaults to [agents].
  const FixedHandoffAgents(this.agents, {List<AcpHandoffAgent>? yoloAgents})
    : yoloAgents = yoloAgents ?? agents;

  /// The agents a chat that asks for permission can hand off to.
  final List<AcpHandoffAgent> agents;

  /// The agents a chat in YOLO mode can hand off to.
  final List<AcpHandoffAgent> yoloAgents;

  @override
  Future<List<AcpHandoffAgent>> list(
    int hostId, {
    required bool startInYoloMode,
  }) async => startInYoloMode ? yoloAgents : agents;
}
