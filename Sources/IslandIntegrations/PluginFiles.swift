import Foundation

/// The embedded adapters are intentionally small and self-contained. No npm
/// install, network access, arbitrary shell interpolation or agent SDK keys.
struct PluginFiles {
    struct File {
        let url: URL
        let data: Data
        let append: Bool
        init(_ url: URL, _ contents: String, append: Bool = false) {
            self.url = url
            self.data = Data(contents.utf8)
            self.append = append
        }
        init(_ url: URL, json: HookJSON) throws {
            self.url = url
            data = try IntegrationFiles.json(json,pretty:true)
            append = false
        }
    }

    static func render(_ definition: HookDefinition, paths: IntegrationPaths, observeOnly: Bool, dshProfile: String? = nil) throws -> [File] {
        let primary = definition.url(paths.home)
        let directory = primary.deletingLastPathComponent()
        let helper = String(IntegrationFiles.text([paths.helper.path]).dropFirst().dropLast())
        let bridge = jsBridge(helper:helper,agent:definition.agent,observeOnly:observeOnly)
        switch definition.format {
        case .antigravity:
            var hooks: HookJSON = ["enabled":true]
            for event in definition.events {
                let handler: HookJSON = ["type":"command","command":definition.command(paths,event:event,observeOnly:true),"timeout":5]
                if event == "PreToolUse" || event == "PostToolUse" {
                    hooks[event] = [["matcher":".*","hooks":[handler]] as HookJSON]
                } else { hooks[event] = [handler] }
            }
            return [
                try File(primary,json:["island":hooks]),
                try File(directory.appendingPathComponent("plugin.json"),json:[
                    "name":"island","displayName":"Island","version":"1.0.0","description":"Local session status for Island."
                ])
            ]
        case .kiro:
            let hooks = definition.events.map { event -> HookJSON in
                ["name":"Island " + event, "trigger":event,"timeout":5, "enabled":true,
                 "action":["type":"command","command":definition.command(paths,event:event,observeOnly:true)]]
            }
            return [try File(primary,json:["version":"v1","hooks":hooks])]
        case .editor:
            let manifest: HookJSON = [
                "name":"terminal-focus", "publisher":"island", "displayName":"Island · Terminal Focus",
                "description":"Reveal a terminal matching the local Island session.",
                "version":"1.0.0", "engines":["vscode":"^1.80.0"], "activationEvents":["onUri"],
                "main":"./extension.js", "extensionKind":["ui"],
                "capabilities":["untrustedWorkspaces":["supported":true]]
            ]
            return [try File(primary,json:manifest), File(directory.appendingPathComponent("extension.js"),editor)]
        case .opencode:
            if definition.agent == "opencode" {
                return [File(primary,bridge + opencode + "\n" + openCodeV2)]
            }
            return [File(primary,bridge + opencode + "\nexport default island\n")]
        case .amp: return [File(primary,bridge + amp)]
        case .pi: return [File(primary,bridge + pi)]
        case .hermes:
            let manifest = "name: island\nversion: 1.0.0\ndescription: Local macOS session status\nauthor: Island\n"
            return [File(primary,hermes(helper:helper)),File(directory.appendingPathComponent("plugin.yaml"),manifest)]
        case .openclaw:
            return [
                File(primary,bridge + openclaw),
                try File(directory.appendingPathComponent("openclaw.plugin.json"),json:[
                    "id":"island","name":"Island","version":"1.0.0","description":"Session events for the local Island app.",
                    "configSchema":["type":"object","additionalProperties":false,"properties":HookJSON()] as HookJSON
                ]),
                try File(directory.appendingPathComponent("package.json"),json:[
                    "name":"island","version":"1.0.0","type":"module","openclaw":["extensions":["./index.js"]]
                ])
            ]
        case .dsh:
            let pluginURL = paths.root.appendingPathComponent("plugins/dsh/island.mjs")
            let module = String(IntegrationFiles.text([pluginURL.path]).dropFirst().dropLast())
            let snippet = "# island:dsh begin\n- insert:\n    - id: island-session-events\n      name: \(module)\n# island:dsh end\n"
            var outputs = [File(pluginURL,bridge + dsh)]
            let profiles = definition.folderURL(paths.home).appendingPathComponent("profiles")
            let supported = ["desktop", "dsh-tui", "acp", "headless"]
            if let dshProfile {
                guard supported.contains(dshProfile) else { throw IntegrationError.invalid("DSH profile") }
                let selected = profiles.appendingPathComponent(dshProfile)
                guard FileManager.default.fileExists(atPath:selected.appendingPathComponent("cordis.yml").path) else {
                    throw IntegrationError.invalid("DSH profile not present")
                }
                outputs.append(File(selected.appendingPathComponent("cordis.patch.yml"),snippet,append:true))
                return outputs
            }
            let locations = supported.map { profiles.appendingPathComponent($0) }
                .filter { FileManager.default.fileExists(atPath:$0.appendingPathComponent("cordis.yml").path) }
            if locations.isEmpty { outputs.append(File(primary,snippet,append:true)) }
            for location in locations { outputs.append(File(location.appendingPathComponent("cordis.patch.yml"),snippet,append:true)) }
            return outputs
        default: throw IntegrationError.invalid(definition.id)
        }
    }

    static func jsBridge(helper: String, agent: String, observeOnly: Bool) -> String {
        #"""
        import { spawn } from 'node:child_process'
        const islandExecutable = \#(helper)
        const islandAgent = '\#(agent)'
        const observe = \#(observeOnly ? "true" : "false")
        const pending = new Map()
        function send(name, id, fields = {}, request = '') {
          if (typeof id !== 'string' || id.length === 0 || (request && pending.has(request))) return Promise.resolve({})
          const wait = Boolean(request && !observe)
          return new Promise(resolve => {
            try {
              const data = JSON.stringify({cwd: process.cwd(), ...fields, hook_event_name: name,
                session_id: id, bridge_protocol: wait ? 'island.v1' : undefined})
              if (Buffer.byteLength(data, 'utf8') > 1048576) return resolve({})
              const args = ['--source', islandAgent]
              if (!wait) args.push('--observe-only')
              const child = spawn(islandExecutable, args, {stdio:['pipe','pipe','ignore'],timeout:wait?7105000:2200})
              if (wait) pending.set(request, child)
              let out = ''
              child.stdout.setEncoding('utf8')
              child.stdout.on('data', chunk => { if (out.length < 262144) out += chunk })
              child.stdin.on('error', () => {})
              child.on('error', () => { if (pending.get(request) === child) pending.delete(request); resolve({}) })
              child.on('close', code => {
                if (wait && pending.get(request) !== child) return resolve({})
                if (wait) pending.delete(request)
                try { resolve(code === 0 ? JSON.parse(out) : {}) } catch { resolve({}) }
              })
              child.stdin.end(data)
            } catch { resolve({}) }
          })
        }
        function cancel(id) {
          const child = pending.get(id)
          if (child) { pending.delete(id); child.kill() }
        }
        function textOf(value) {
          if (typeof value === 'string') return value
          if (Array.isArray(value)) return value.filter(x => x?.type === 'text').map(x => x.text).join('\n')
          return ''
        }

        """#
    }

    static let editor = #"""
    'use strict'
    const vscode = require('vscode')
    const {execFile} = require('node:child_process')
    const snapshot = () => new Promise(resolve => {
      execFile('/bin/ps', ['-axo','pid=,ppid=,tty='], {timeout:1500,maxBuffer:1024*1024}, (error, output) => {
        const rows = new Map()
        if (!error) for (const line of output.split('\n')) {
          const parts = line.trim().split(/\s+/)
          if (/^\d+$/.test(parts[0])) rows.set(Number(parts[0]), {ppid:Number(parts[1]),tty:parts[2]})
        }
        resolve(rows)
      })
    })
    exports.activate = context => {
      context.subscriptions.push(vscode.window.registerUriHandler({
        async handleUri(uri) {
          if (uri.path !== '/jump' || uri.query.length > 8192) return
          const values = new URLSearchParams(uri.query)
          const pid = Number(values.get('pid'))
          const path = values.get('cwd') || ''
          const tty = (values.get('tty') || '').replace(/^\/dev\//,'')
          const rows = await snapshot()
          const chain = []
          for (let at = pid; at > 1 && rows.has(at) && chain.length < 32 && !chain.includes(at); at = rows.get(at).ppid) chain.push(at)
          const matches = []
          for (const terminal of vscode.window.terminals) {
            const processId = await terminal.processId
            const rank = chain.indexOf(processId)
            const sameTTY = /^tty[a-zA-Z0-9]+$/.test(tty) && rows.get(processId)?.tty === tty
            const sameFolder = path.startsWith('/') && path === terminal.shellIntegration?.cwd?.fsPath
            if (rank >= 0 || sameTTY || sameFolder) matches.push({ terminal, rank: rank >= 0 ? rank : (sameTTY ? 50 : 100) })
          }
          matches.sort((a,b) => a.rank - b.rank)
          if (!matches.length || matches[1]?.rank === matches[0].rank) return
          matches[0].terminal.show(false)
        }
      }))
    }
    """#

    static let opencode = #"""
    async function island({client, directory}) {
      const replies = new Map()
      const sessions = new Map()
      const busy = new Set()
      const base = id => ({cwd:sessions.get(id)?.directory || directory, parent_session_id:sessions.get(id)?.parentID})
      async function permission(id, body) {
        const requestID = body.id || body.requestID
        const v2 = typeof client?.permission?.reply === 'function'
        const v1 = typeof client?.postSessionIdPermissionsPermissionId === 'function'
        const input = body.metadata || {patterns:body.patterns}
        const response = await send('PermissionRequest', id, {...base(id),
          tool_name: body.permission || body.type || 'Permission', tool_input:input},
          (v2 || v1) ? requestID : '')
        if (!requestID || !['allow','deny'].includes(response.action)) return
        const choice = response.action === 'allow' ? 'once' : 'reject'
        if (v2) await client.permission.reply({requestID,reply:choice})
        else if (v1) await client.postSessionIdPermissionsPermissionId({path:{id,permissionID:requestID},body:{response:choice}})
      }
      async function question(id, body) {
        const requestID = body.id || body.requestID
        const available = typeof client?.question?.reply === 'function'
        const questions = Array.isArray(body.questions) ? body.questions.map((q,n) => ({...q,id:'q'+(n+1)})) : []
        const response = await send('Question', id, {...base(id),tool_name:'Question',tool_input:{questions}}, available ? requestID : '')
        if (available && requestID && response.action === 'answer') {
          const answers = questions.map(q => response.answers?.[q.id])
          if (answers.every(a => Array.isArray(a) && a.length)) await client.question.reply({requestID,answers})
        }
      }
      return {
        'chat.message': async (info,out) => {
          const id = info.sessionID
          busy.add(id)
          await send('UserPromptSubmit',id,{...base(id),prompt:textOf(out.parts),model:info.model?.modelID})
        },
        'tool.execute.before': async (info,out) => { await send('PreToolUse',info.sessionID,{...base(info.sessionID),tool_name:info.tool,tool_input:out.args}) },
        'tool.execute.after': async info => { await send('PostToolUse',info.sessionID,{...base(info.sessionID),tool_name:info.tool}) },
        event: async ({event}) => {
          const p = event.properties || event.data || {}
          const id = p.sessionID || p.info?.sessionID || p.part?.sessionID || p.info?.id
          if (['permission.replied','question.replied','question.rejected'].includes(event.type)) {
            cancel(p.requestID || p.id)
            await send('PermissionResult',id,base(id))
            return
          }
          if (!id) return
          switch (event.type) {
            case 'session.created':
              sessions.set(id,p.info)
              await send('SessionStart',id,base(id)); break
            case 'session.updated':
              sessions.set(id,p.info); break
            case 'session.status':
              if (p.status?.type === 'busy' && !busy.has(id)) { busy.add(id); await send('UserPromptSubmit',id,base(id)) }
              break
            case 'message.part.updated':
              if (p.part?.type === 'text') replies.set(id,p.part.text)
              break
            case 'permission.asked': void permission(id,p).catch(() => {}); break
            case 'question.asked': void question(id,p).catch(() => {}); break
            case 'session.idle':
              await send('Stop',id,{...base(id),last_assistant_message:replies.get(id)})
              replies.delete(id); busy.delete(id); break
            case 'session.error':
              busy.delete(id); replies.delete(id); await send('StopFailure',id,base(id)); break
            case 'session.deleted':
              sessions.delete(id); busy.delete(id); replies.delete(id); await send('SessionEnd',id,base(id)); break
          }
        }
      }
    }
    """#

    static let pi = #"""
    export default function install(pi) {
      const listen = (name, hook) => pi.on(name, async (event, ctx) => {
        const id = ctx.sessionManager?.getSessionId?.()
        const fields = { cwd:ctx.cwd, model:ctx.model?.id, tool_name:event.toolName, tool_input:event.input,
          transcript_path:ctx.sessionManager?.getSessionFile?.() }
        if (hook === 'UserPromptSubmit') fields.prompt = event.prompt || event.text
        if (hook === 'Stop') {
          const last = event.messages?.filter(m => m.role === 'assistant').at(-1)
          fields.last_assistant_message = textOf(last?.content)
          if (last?.stopReason === 'error') return void await send('StopFailure',id,fields)
        }
        await send(hook,id,fields)
      })
      listen('session_start','SessionStart')
      listen('before_agent_start','UserPromptSubmit')
      listen('tool_call','PreToolUse')
      listen('tool_result','PostToolUse')
      listen('agent_end','Stop')
      listen('session_shutdown','SessionEnd')
    }
    """#

    static let amp = #"""
    export default function setup(amp) {
      for (const [name,hook] of Object.entries({'session.start':'SessionStart','agent.start':'UserPromptSubmit',
            'tool.call':'PreToolUse','tool.result':'PostToolUse','agent.end':'Stop'})) {
        amp.on(name, async (event,ctx) => {
          const thread = event.thread || ctx?.thread
          const id = thread?.id || event.threadID || event.threadId
          const messages = thread?.messages || event.messages || []
          const text = textOf(messages.at(-1)?.content)
          await send(hook,id,{cwd:ctx?.cwd || process.cwd(),tool_name:event.tool,tool_input:event.input,
            prompt:hook === 'UserPromptSubmit' ? text : undefined, last_assistant_message:hook === 'Stop' ? text : undefined})
        })
      }
    }
    """#

    static let openclaw = #"""
    export default {
      id: 'island', name: 'Island',
      register(api) {
        const types = {session_start:'SessionStart',before_agent_start:'UserPromptSubmit',before_tool_call:'PreToolUse',
          after_tool_call:'PostToolUse',agent_end:'Stop',session_end:'SessionEnd'}
        for (const [name,hook] of Object.entries(types)) {
          api.on(name, async (event,ctx) => {
            const id = ctx.sessionId || event.sessionId || ctx.sessionKey || event.sessionKey
            await send(event.success === false && hook === 'Stop' ? 'StopFailure' : hook,id,{
              cwd:ctx.workspaceDir || process.cwd(), prompt:event.prompt,tool_name:event.toolName,
              tool_input:event.params, last_assistant_message: textOf(event.messages?.at(-1)?.content)})
          })
        }
      }
    }
    """#

    static let dsh = #"""
    export const name = 'island-session-events'
    export function apply(ctx) {
      const latest = new Map()
      ctx.on('session/event', (session, event) => {
        const id = String(session.id)
        const data = event.data || {}
        const fields = {cwd:session.cwd || session.workspace?.cwd || process.cwd()}
        switch (event.type) {
          case 'user/message':
            void send('UserPromptSubmit',id,{...fields,prompt:textOf(data.content || data.message?.content || data.text)}); break
          case 'turn/start': void send('UserPromptSubmit',id,fields); break
          case 'assistant/message': latest.set(id,textOf(data.content || data.message?.content || data.text)); break
          case 'tool/start':
          case 'tool/call': void send('PreToolUse',id,{...fields,tool_name:data.name||data.toolName,tool_input:data.args||data.arguments}); break
          case 'tool/end':
          case 'tool/result': void send('PostToolUse',id,{...fields,tool_name:data.name||data.toolName}); break
          case 'turn/end':
            void send(data.reason === 'error' ? 'StopFailure' : 'Stop',id,{...fields,last_assistant_message:latest.get(id)})
            latest.delete(id); break
        }
      })
    }
    """#

    static func hermes(helper: String) -> String {
        #"""
        import json
        import os
        import subprocess

        def register(ctx):
            def observer(event):
                def receive(**kwargs):
                    sid = kwargs.get("session_id") or kwargs.get("session_key")
                    if not sid:
                        return
                    kind = event
                    if kind == "End":
                        if kwargs.get("interrupted"):
                            kind = "Interrupt"
                        elif kwargs.get("completed") is False:
                            kind = "StopFailure"
                        else:
                            return
                    payload = dict(session_id=str(sid), hook_event_name=kind, cwd=os.getcwd())
                    if kind == "UserPromptSubmit":
                        payload["prompt"] = str(kwargs.get("user_message") or "")
                    elif kind == "Stop":
                        payload["last_assistant_message"] = str(kwargs.get("assistant_response") or "")
                    elif kind == "Notification":
                        payload["notification_type"] = "permission_prompt"
                        payload["tool_name"] = "Bash"
                        payload["tool_input"] = {"command": str(kwargs.get("command") or "")}
                    elif kind in ("PreToolUse", "PostToolUse"):
                        payload["tool_name"] = kwargs.get("tool_name")
                        payload["tool_input"] = kwargs.get("args") or {}
                    if kwargs.get("model"):
                        payload["model"] = str(kwargs["model"])
                    try:
                        data = json.dumps(payload, ensure_ascii=False).encode()
                        if len(data) < 1048576:
                            subprocess.run([\#(helper), "--source", "hermes", "--observe-only"], input=data,
                                           timeout=2, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
                    except (TypeError, ValueError, OSError, subprocess.SubprocessError):
                        pass
                return receive
            for name, kind in {
                "on_session_start":"SessionStart", "on_session_end":"End",
                "pre_llm_call":"UserPromptSubmit", "post_llm_call":"Stop",
                "on_tool_start":"PreToolUse", "post_tool_call":"PostToolUse",
                "pre_approval_request":"Notification", "post_approval_response":"PermissionResult"
            }.items():
                ctx.register_hook(name, observer(kind))
        """#
    }
}
