import Foundation

import Starscream

class StarscreamDelegate : NSObject, WebSocketDelegate {
	let settings = Settings.shared()
	var socket: WebSocket? = nil
	var socket_state: SocketState = SocketState.Disconnected(false)
	var request_manager = RequestManager.sharedManager
	static let sharedDelegate = StarscreamDelegate()

	/// Called (on the main queue) when an open or opening connection drops without disconnect() being called.
	/// ServerDelegate uses it to schedule a reconnect.
	var onUnexpectedDisconnect: (() -> Void)? = nil
	/// Called (on the main queue) when the connection is established. ServerDelegate uses it to reset the retry backoff.
	var onConnected: (() -> Void)? = nil

	/// Watchdog: if nothing at all (text, ping, pong) arrives for this long, treat the connection as dead.
	/// The server pings every 30 s, so 120 s means several missed pings.
	static let silence_limit: TimeInterval = 120
	var last_activity = Date()
	var watchdog: DispatchSourceTimer? = nil

	/// A connection attempt that has not connected or failed after this long is dropped, so a retry
	/// is always scheduled. Without it, an attempt stuck in Connecting stopped all reconnects for good.
	static let connect_timeout: TimeInterval = 15
	var connect_timer: DispatchWorkItem? = nil
	/// Set only by the current socket's .connected event. The timer checks this, not socket_state,
	/// so a state set by anything else can't hide a connection that never opened.
	var socket_did_connect = false

	func startWatchdog() {
		stopWatchdog()
		last_activity = Date()
		let timer = DispatchSource.makeTimerSource(queue: .main)
		timer.schedule(deadline: .now() + 30, repeating: 30)
		timer.setEventHandler { [weak self] in
			guard let self = self else { return }
			let silent = Date().timeIntervalSince(self.last_activity)
			if silent > StarscreamDelegate.silence_limit {
				Const.log("event=remote.watchdog.dead_connection silent_s=\(Int(silent))", warning: true)
				self.socket?.forceDisconnect()
				self.socketDisconnected()
			}
		}
		watchdog = timer
		timer.resume()
	}

	func stopWatchdog() {
		watchdog?.cancel()
		watchdog = nil
	}

	/// Runs on the main queue, where Starscream delivers socket events.
	func startConnectTimer(for client: WebSocket) {
		connect_timer?.cancel()
		let item = DispatchWorkItem { [weak self, weak client] in
			guard let self = self, let client = client, client === self.socket else { return }
			guard !self.socket_did_connect else { return }
			Const.log("event=remote.connect.timeout after_s=\(Int(StarscreamDelegate.connect_timeout))", warning: true)
			client.delegate = nil
			client.forceDisconnect()
			self.socketDisconnected()
		}
		connect_timer = item
		DispatchQueue.main.asyncAfter(deadline: .now() + StarscreamDelegate.connect_timeout, execute: item)
	}

	func stopConnectTimer() {
		connect_timer?.cancel()
		connect_timer = nil
	}

	func registerAndConnect() -> Bool {
		guard let id = (settings.remote_id ?? getID()) else {
			return false
		}

		Const.log("Got remote id: '\(id)'")

		settings.remote_id = id
		let url_encoded = settings.password.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed) ?? settings.password

		guard let conn_str = URL(string: "http\(settings.remote_secure ? "s" : "")://\(settings.remote_addr)/connect?id=\(id)&key=\(url_encoded)&sock_type=host") else {
			return false
		}
		var req = URLRequest(url: conn_str)
		req.timeoutInterval = 5

		let pinner = FoundationSecurity(allowSelfSigned: true)

		/// Drop any previous socket first, so its late events can't be mistaken for the new connection's.
		if let old = socket {
			old.delegate = nil
			old.forceDisconnect()
		}

		let client = WebSocket(request: req, certPinner: pinner)
		client.respondToPingWithPong = true
		client.delegate = self
		socket = client
		socket_did_connect = false

		/// Set Connecting before connect(): a refused connection can report its error on the main queue
		/// before this (background) thread gets past connect(). If the state were still Disconnected then,
		/// socketDisconnected() ignored the error, no retry was scheduled, and the phone never reconnected.
		setSocketState(new_state: .Connecting)
		DispatchQueue.main.async { self.startConnectTimer(for: client) }

		client.connect()

		return true
	}

	func disconnect() {
		// need to set disconnected state before actually disconnecting
		// or else it'll think we accidentally disconnected and will try to reconnect
		setSocketState(new_state: .Disconnected(false))
		stopWatchdog()
		DispatchQueue.main.async { self.stopConnectTimer() }

		socket?.disconnect()
		_ = self.deregister() // eh we'll handle the result later

		settings.remote_id = nil
	}

	func getID() -> String? {
		let url_encoded = settings.password.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed) ?? settings.password

		let id_req = settings.remote_id != nil ? "&id_req=\(settings.remote_id ?? "")" : ""

		guard let url = URL(string: "http\(settings.remote_secure ? "s" : "")://\(settings.remote_addr)/register?key=\(url_encoded)&host_key=\(url_encoded)&reg_type=hostclient\(id_req)") else {
			Const.log("Error: You have characters in your remote address which should not be in URLs. Please remove them")

			return nil
		}
		var ret_str: String? = nil

		let group = DispatchGroup()
		group.enter()

		Const.log("Creating session with url \(url)")

		self.getURLSessionAndRequest(url, completion: {(data, _, _) in
			if let data = data {
				ret_str = String(data: data, encoding: .utf8)
			}
			group.leave()
		})

		group.wait()
		return ret_str
	}

	func deregister() -> Bool {
		var succeeded = true

		guard let id = settings.remote_id, id.count > 0 else {
			// still return true 'cause we didn't even have to deregister
			return true
		}

		let url_encoded = settings.password.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed) ?? settings.password
		guard let url = URL(string: "http\(settings.remote_secure ? "s" : "")://\(settings.remote_addr)/remove?id=\(id)&key=\(url_encoded)&host_key=\(url_encoded)") else {
			Const.log("Error: You have characters in your remote address which should not be in URLs. Please remove them")

			return false
		}

		let group = DispatchGroup()
		group.enter()

		Const.log("Removing session with id \(settings.remote_id ?? "unknown")")

		self.getURLSessionAndRequest(url, completion: {(data, _, error) in
			if let err = error {
				Const.log("Could not remove session: \(err)")
				succeeded = false
			}

			group.leave()
		})

		group.wait()
		return succeeded
	}

	func getURLSessionAndRequest(_ url: URL, completion: @escaping (_: Data?, _: URLResponse?, _: Error?) -> Void) {
		var request = URLRequest(url: url)
		request.httpMethod = "GET"

		let config = URLSessionConfiguration.default
		config.timeoutIntervalForRequest = 10
		config.timeoutIntervalForResource = 10

		let urlSession: URLSession = {
			if settings.remote_bypass_cert {
				return URLSession(configuration: config, delegate: self, delegateQueue: nil)
			} else {
				return URLSession(configuration: config)
			}
		}()

		let task = urlSession.dataTask(with: request, completionHandler: completion)
		task.resume()
	}

	func didReceive(event: WebSocketEvent, client: WebSocket) {
		/// Ignore late events from a socket we've already replaced.
		guard client === socket else { return }
		last_activity = Date()

		switch event {
			case .text(_):
				break
			default:
				Const.log("Received event: \(event)")
		}
		switch event {
			case .connected(_):
				stopConnectTimer()
				socket_did_connect = true
				setSocketState(new_state: .Connected)
				startWatchdog()
				onConnected?()
			case .disconnected(_, _), .cancelled, .error(_), .reconnectSuggested(true):
				socketDisconnected()
			case .text(let string):
				// we can't really just send a battery message when they first connect since the .connected(_) event
				// is only called when it first connects to the remote server, so I guess just send it whenever they request anything?
				// Ideally we'd have a way of detecting the first request from a certain host, and only sending it on that, but nothing
				// like that yet.
				DispatchQueue.main.async {
					self.sendBattery()
				}
				request_manager.handleString(string)
			default:
				break
		}
	}

	func socketDisconnected() {
		switch socket_state {
			case .Disconnected(_):
				break
			default:
				setSocketState(new_state: .Disconnected(true))
				stopWatchdog()
				stopConnectTimer()
				Const.log("event=remote.disconnected.unexpected", warning: true)
				DispatchQueue.main.async { self.onUnexpectedDisconnect?() }
		}
	}

	/// The state changes at once, on the caller's thread, so later events see it; observers are told
	/// on the main queue.
	func setSocketState(new_state: SocketState) {
		socket_state = new_state
		DispatchQueue.main.async {
			NotificationCenter.default.post(name: Notification.Name(Const.ss_changed_notification), object: new_state)
		}
	}

	func sendBattery() {
		let perc = Const.getBatteryLevel()
		let state = Const.getBatteryState()
		let charging = state == .charging || state == .full

		let msg = SocketMessage.battery(perc, charging: charging)
		Const.log("Sending battery msg: \(msg)")
		self.sendData(data: msg.json())
	}

	func sendTyping(_ chat: String, typing: Bool) {
		let msg = SocketMessage.typing(chat, active: typing)
		Const.log("Sending typing msg: \(msg)")
		self.sendData(data: msg.json())
	}

	func sendNewMessage(_ msg: [String:Any]) {
		let new_msg = SocketMessage.newMessage(msg)
		Const.log("Sending new msg: \(msg)")
		self.sendData(data: new_msg.json())
	}

	func sendData(data: Any) {
		let json = Const.encodeToJson(object: data, title: nil)
		Const.log("Sending data: \(json)")
		socket?.write(string: json)
	}
}

extension StarscreamDelegate : URLSessionDelegate {
	func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
		let urlCredential = URLCredential(trust: challenge.protectionSpace.serverTrust!)
		completionHandler(.useCredential, urlCredential)
	}
}

enum SocketState {
	case Connected, Connecting, Disconnected(Bool), Reconnecting, FailedConnect
}
