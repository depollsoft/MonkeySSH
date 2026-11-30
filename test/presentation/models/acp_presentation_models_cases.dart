// ignore_for_file: public_member_api_docs

import 'acp_attachment_picker_adapters_cases.dart';
import 'acp_background_activity_cases.dart';
import 'acp_elicitation_questions_cases.dart';
import 'acp_resumable_sessions_cases.dart';
import 'acp_slash_command_cases.dart';
import 'acp_subagent_presentation_cases.dart';
import 'acp_timeline_cases.dart';
import 'acp_timeline_mapper_cases.dart';
import 'acp_tool_presentation_mapper_cases.dart';
import 'acp_transcript_markdown_cases.dart';
import 'acp_transcript_search_cases.dart';
import 'acp_unread_cases.dart';

/// Registers tests from acp_presentation_models_test.dart.
void registerPresentationModelsAcpPresentationModelsTests() {
  registerAcpAttachmentPickerAdaptersTests();
  registerAcpBackgroundActivityTests();
  registerAcpElicitationQuestionsTests();
  registerAcpResumableSessionsTests();
  registerAcpSlashCommandTests();
  registerAcpSubagentPresentationTests();
  registerAcpTimelineTests();
  registerAcpTimelineMapperTests();
  registerAcpToolPresentationMapperTests();
  registerAcpTranscriptMarkdownTests();
  registerAcpTranscriptSearchTests();
  registerAcpUnreadTests();
}
