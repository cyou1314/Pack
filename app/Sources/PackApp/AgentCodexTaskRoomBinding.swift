import Foundation
import PackCore

extension AgentRoomReplyTarget {
    /// Only projects an already read, active collaboration step into the task scope.
    /// No AppState route calls this adapter or installs an App Server transport.
    func codexTaskBinding(connectionID: UUID, workspaceLeaseID: UUID, workspacePath: String,
                          model: String, run: AgentCollaborationPreview,
                          stepKey: String) -> AgentCodexTaskProtocol<AgentRoomReplyTarget>.Binding? {
        .init(connectionID: connectionID, workspaceLeaseID: workspaceLeaseID,
              workspacePath: workspacePath, model: model, room: self,
              roomID: roomID, hubURL: hubURL, run: run, stepKey: stepKey)
    }
}
