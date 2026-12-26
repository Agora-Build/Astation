//! Online host-work adapters. Stable caller identities recover outcomes; these
//! routes never retry launch or publish requests after an ambiguous transport loss.
use super::{client::HostedConnection, invalid, lost, stale};
use crate::station_integrations::{error, IntegrationState};
use atem_client::session::{
    host_work::{HostTarget, Request as WorkRequest},
    items::{Message as AgentMessage, Request as ItemRequest},
    new_id,
    workspace::WorkspaceSpec,
};
use axum::{
    extract::{DefaultBodyLimit, Path, State},
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    routing::{get, post},
    Json, Router,
};
use serde::Deserialize;
use serde_json::json;

pub(super) fn routes() -> Router<IntegrationState> {
    Router::new()
        .route(
            "/api/agent/v1/integrations/:id/hosts/:host/profiles",
            get(profiles),
        )
        .route(
            "/api/agent/v1/integrations/:id/hosts/:host/launches",
            post(launch),
        )
        .route(
            "/api/agent/v1/integrations/:id/hosts/:host/launches/:request",
            post(launch_query),
        )
        .route(
            "/api/agent/v1/integrations/:id/hosts/:host/messages",
            post(publish),
        )
        .route(
            "/api/agent/v1/integrations/:id/hosts/:host/messages/:message",
            post(message_query),
        )
        .route(
            "/api/agent/v1/integrations/:id/hosts/:host/tasks/:task",
            post(work_query),
        )
        .route(
            "/api/agent/v1/integrations/:id/hosts/:host/tasks/:task/reply",
            post(reply_query),
        )
        .route(
            "/api/agent/v1/integrations/:id/hosts/:host/tasks/:task/interrupt",
            post(interrupt_task),
        )
        .layer(DefaultBodyLimit::max(262_144))
        .route(
            "/api/agent/v1/integrations/:id/hosts/:host/sessions/:session/marks",
            post(super::marks::publish).layer(DefaultBodyLimit::max(12 * 1024 * 1024)),
        )
        .layer(axum::middleware::from_fn(gate))
}

async fn gate(request: axum::extract::Request, next: axum::middleware::Next) -> Response {
    if cfg!(feature = "host-work-api") {
        next.run(request).await
    } else {
        error(StatusCode::SERVICE_UNAVAILABLE, "host_work_not_verified")
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Launch {
    host: HostTarget,
    request_id: String,
    profile_id: String,
    profile_revision: u64,
    expires_at: u64,
    workspace: WorkspaceSpec,
    #[serde(default)]
    project_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Publish {
    host: HostTarget,
    message: AgentMessage,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Query {
    host: HostTarget,
}

#[derive(Clone, Copy)]
enum Operation {
    Profiles,
    Launch,
    LaunchQuery,
    Publish,
    MessageQuery,
    Task,
    Interrupt,
}

// Auth #14 / Portal #25 confirmed these scopes. The separate build gate
// remains off until participating verifiers and live acceptance are ready.
impl Operation {
    fn scope(self) -> &'static str {
        match self {
            Self::Profiles | Self::Launch | Self::LaunchQuery => "agent.launch",
            Self::Publish | Self::MessageQuery => "agent.message",
            Self::Task => "agent.notify",
            Self::Interrupt => "agent.interrupt",
        }
    }

    fn additional_scopes(self) -> &'static [&'static str] {
        match self {
            // A message is delivered to an agent, as a task is.
            Self::Publish => &["agent.notify", "agent.prompt"],
            Self::Task => &["agent.message", "agent.prompt"],
            Self::Interrupt => &["agent.notify", "agent.message", "agent.prompt"],
            _ => &[],
        }
    }
}

async fn profiles(
    State(state): State<IntegrationState>,
    Path((id, host)): Path<(String, String)>,
    headers: HeaderMap,
) -> Response {
    execute(state.0, id, host, headers, Operation::Profiles, None)
        .await
        .unwrap_or_else(|e| e)
}

async fn launch(
    State(state): State<IntegrationState>,
    Path((id, host)): Path<(String, String)>,
    headers: HeaderMap,
    Json(call): Json<Launch>,
) -> Response {
    let request = WorkRequest::Launch {
        v: 1,
        id: new_id(),
        host: call.host,
        request_id: call.request_id,
        profile_id: call.profile_id,
        profile_revision: call.profile_revision,
        expires_at: call.expires_at,
        workspace: call.workspace,
        auth: None,
        model: None,
        project_id: call.project_id,
    };
    execute(state.0, id, host, headers, Operation::Launch, Some(request))
        .await
        .unwrap_or_else(|e| e)
}

async fn publish(
    State(state): State<IntegrationState>,
    Path((id, host)): Path<(String, String)>,
    headers: HeaderMap,
    Json(call): Json<Publish>,
) -> Response {
    let request = WorkRequest::Item(ItemRequest::message_publish(&new_id(), &call.host, call.message));
    execute(
        state.0,
        id,
        host,
        headers,
        Operation::Publish,
        Some(request),
    )
    .await
    .unwrap_or_else(|e| e)
}

macro_rules! request_by_id {
    ($handler:ident, $operation:ident, $request:expr) => {
        async fn $handler(
            State(state): State<IntegrationState>,
            Path((id, host, identity)): Path<(String, String, String)>,
            headers: HeaderMap,
            Json(call): Json<Query>,
        ) -> Response {
            let build: fn(&HostTarget, &str) -> WorkRequest = $request;
            let request = Some(build(&call.host, &identity));
            execute(state.0, id, host, headers, Operation::$operation, request)
                .await
                .unwrap_or_else(|e| e)
        }
    };
}
request_by_id!(launch_query, LaunchQuery, |host, id| WorkRequest::LaunchQuery {
    v: 1,
    id: new_id(),
    host: host.clone(),
    request_id: id.into(),
});
request_by_id!(message_query, MessageQuery, |host, id| {
    WorkRequest::Item(ItemRequest::message_query(&new_id(), host, id))
});
request_by_id!(work_query, Task, |host, id| {
    WorkRequest::Item(ItemRequest::work_query(&new_id(), host, id))
});
request_by_id!(reply_query, Task, |host, id| WorkRequest::ReplyQuery {
    v: 1,
    id: new_id(),
    host: host.clone(),
    task_id: id.into(),
});
request_by_id!(interrupt_task, Interrupt, |host, id| {
    WorkRequest::Item(ItemRequest::work_interrupt(&new_id(), host, id, None))
});

async fn execute(
    state: Option<std::sync::Arc<crate::station_integrations::StationIntegrations>>,
    integration: String,
    host_id: String,
    headers: HeaderMap,
    operation: Operation,
    request: Option<WorkRequest>,
) -> Result<Response, Response> {
    let runtime = state.ok_or_else(lost)?;
    let _permit = runtime
        .requests
        .try_acquire()
        .map_err(|_| error(StatusCode::TOO_MANY_REQUESTS, "integration_busy"))?;
    if let Some(request) = &request {
        WorkRequest::from_data(&request.to_json()["data"]).map_err(|_| invalid())?;
        if request.host().atem_device_id != host_id {
            return Err(stale());
        }
    }
    let mut admission = runtime
        .admit(&integration, &headers, operation.scope())
        .await?;
    let additional = operation.additional_scopes();
    if !additional.is_empty() {
        admission.additional_operations.extend_from_slice(additional);
        runtime.recheck(&admission).await?;
    }
    if let Some(WorkRequest::Item(ItemRequest::MessagePublish { message, .. })) = &request {
        if message.sender != format!("service:{}", admission.context.service_id) {
            return Err(error(StatusCode::FORBIDDEN, "invalid_message_sender"));
        }
        // This generic adapter accepts inline text only, no context snapshots.
        if !message.context.is_empty() {
            return Err(error(
                StatusCode::BAD_REQUEST,
                "context_publication_not_supported",
            ));
        }
    }
    let mut connection = HostedConnection::open(
        &runtime,
        &admission.context,
        &admission.token.service_fingerprint,
        &host_id,
    )
    .await?;
    let welcome = connection.attached.welcome();
    let host = HostTarget {
        account_id: welcome.account_id.clone(),
        atem_device_id: welcome.atem_device_id.clone(),
        host_trust_gen: welcome.host_trust_gen,
    };
    let request = request.unwrap_or_else(|| WorkRequest::Profiles {
        v: 1,
        id: new_id(),
        host: host.clone(),
    });
    if request.host() != &host {
        return Err(stale());
    }
    connection.recheck(&runtime, &admission).await?;
    let frame = connection
        .attached
        .send(&request.to_json(), connection.now())
        .map_err(|_| invalid())?;
    connection.send(frame).await?;
    let events = connection
        .until(|v| v["type"] == "session" && v["data"]["re"] == request.id())
        .await?;
    connection.recheck(&runtime, &admission).await?;
    let event = events
        .into_iter()
        .find(|v| v["type"] == "session" && v["data"]["re"] == request.id())
        .ok_or_else(lost)?;
    if event["data"]["op"] == "error" {
        let code = event["data"]["code"]
            .as_str()
            .unwrap_or("invalid_agent_request");
        return Err(error(
            match code {
                "forbidden" | "unauthorized" => StatusCode::FORBIDDEN,
                "busy" => StatusCode::SERVICE_UNAVAILABLE,
                "request_id_reused" | "stale_target" => StatusCode::CONFLICT,
                _ => StatusCode::BAD_REQUEST,
            },
            code,
        ));
    }
    let response =
        atem_client::session::host_work::Response::from_data(&event["data"]).map_err(|_| lost())?;
    if !response.answers(&request) {
        return Err(lost());
    }
    Ok(Json(json!({"host": response.host, "result": response.result})).into_response())
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{body::Body, http::Request};
    use serde_json::Value;
    use tower::ServiceExt;

    #[tokio::test]
    async fn routes_remain_disabled_in_an_existing_hosted_build() {
        let router = routes().with_state(IntegrationState(None));
        for (method, path, body) in [
            ("GET", "profiles", Value::Null),
            (
                "POST",
                "launches",
                json!({"host":{"account_id":"account","atem_device_id":"host","host_trust_gen":1},
                "request_id":new_id(),"profile_id":"backend","profile_revision":1,"expires_at":100,
                "workspace":{"id":"ws-aaaaaaaaaaaa"}}),
            ),
            (
                "POST",
                "messages/not-a-message",
                json!({"host":{"account_id":"account","atem_device_id":"host","host_trust_gen":1}}),
            ),
            (
                "POST",
                "tasks/11111111-1111-4111-8111-111111111111/reply",
                json!({"host":{"account_id":"account","atem_device_id":"host","host_trust_gen":1}}),
            ),
            (
                "POST",
                "tasks/11111111-1111-4111-8111-111111111111/interrupt",
                json!({"host":{"account_id":"account","atem_device_id":"host","host_trust_gen":1}}),
            ),
        ] {
            let response = router
                .clone()
                .oneshot(
                    Request::builder()
                        .method(method)
                        .uri(format!("/api/agent/v1/integrations/test/hosts/host/{path}"))
                        .header("content-type", "application/json")
                        .body(Body::from(body.to_string()))
                        .unwrap(),
                )
                .await
                .unwrap();
            assert_eq!(response.status(), StatusCode::SERVICE_UNAVAILABLE);
            let bytes = axum::body::to_bytes(response.into_body(), 4096)
                .await
                .unwrap();
            let value: Value = serde_json::from_slice(&bytes).unwrap();
            assert_eq!(
                value["error"]["code"],
                if cfg!(feature = "host-work-api") {
                    "host_connection_lost"
                } else {
                    "host_work_not_verified"
                }
            );
        }
    }

    #[test]
    fn shared_request_vectors_run_through_the_actual_sdk() {
        let vectors: Value = serde_json::from_str(include_str!(
            "../../../native-remote/Tests/AstationRemoteTests/Fixtures/host-work-requests-v1.json"
        ))
        .unwrap();
        for case in vectors["cases"].as_array().unwrap() {
            let raw = case["raw"]
                .as_str()
                .map(str::to_owned)
                .unwrap_or_else(|| case["message"].to_string());
            assert_eq!(
                WorkRequest::decode(raw.as_bytes()).is_ok(),
                case["valid"].as_bool().unwrap(),
                "{}",
                case["name"]
            );
        }
    }

    #[test]
    fn http_launch_rejects_commands_paths_environment_and_unrelated_fields() {
        let mut valid = json!({"host":{"account_id":"account","atem_device_id":"host","host_trust_gen":1},
            "request_id":new_id(),"profile_id":"approved","profile_revision":1,"expires_at":1_793_620_860_000_u64});
        assert!(serde_json::from_value::<Launch>(valid.clone()).is_err());
        valid["workspace"] = json!({"id":"ws-aaaaaaaaaaaa"});
        assert!(serde_json::from_value::<Launch>(valid.clone()).is_ok());
        valid["project_id"] = json!(new_id());
        assert!(serde_json::from_value::<Launch>(valid.clone()).unwrap().project_id.is_some());
        for field in ["command", "cwd", "args", "env", "takeover", "text"] {
            let mut bad = valid.clone();
            bad[field] = json!("unapproved");
            assert!(serde_json::from_value::<Launch>(bad).is_err(), "{field}");
        }
    }

    #[test]
    fn prompt_scope_never_implies_launch_and_a_message_needs_every_scope_of_its_delivery() {
        assert_eq!(Operation::Launch.scope(), "agent.launch");
        assert_eq!(Operation::Profiles.scope(), "agent.launch");
        assert_eq!(Operation::Publish.scope(), "agent.message");
        assert_eq!(Operation::Publish.additional_scopes(), ["agent.notify", "agent.prompt"]);
        assert_eq!(Operation::Task.scope(), "agent.notify");
        assert_eq!(Operation::Interrupt.scope(), "agent.interrupt");
    }
}
