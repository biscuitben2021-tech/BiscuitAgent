import Foundation

/// Embedded single-page web client served to phones over the local network.
/// Production-quality dark-themed chat UI with glassmorphism, markdown rendering,
/// syntax-highlighted code blocks, conversation sidebar, streaming indicators,
/// and responsive design. Vanilla HTML/CSS/JS, no build tools needed.
enum WebClientHTML {
    static let html = """
    <!DOCTYPE html>
    <html lang="en">
    <head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no">
    <title>Biscuits</title>
    <style>
    *{margin:0;padding:0;box-sizing:border-box;}
    :root{
      --bg:#0d0d0f;--bg2:#131316;--surface:rgba(28,28,35,0.85);--surface2:rgba(38,38,48,0.8);
      --surface-solid:#1c1c23;--surface2-solid:#262630;
      --border:rgba(255,255,255,0.06);--border2:rgba(255,255,255,0.1);
      --text:#e4e4e9;--text2:#8e8ea0;--text3:#5a5a6e;
      --gold:#C89B3C;--gold-dim:rgba(200,155,60,0.15);--gold-glow:rgba(200,155,60,0.3);
      --blue:#5B8DEF;--blue-dim:rgba(91,141,239,0.12);
      --green:#4ADE80;--red:#EF4444;--orange:#F59E0B;
      --code-bg:rgba(0,0,0,0.4);--code-border:rgba(255,255,255,0.08);
      --radius:16px;--radius-sm:10px;--radius-xs:6px;
      --font:-apple-system,BlinkMacSystemFont,'Segoe UI','Inter',sans-serif;
      --mono:'SF Mono','Fira Code','JetBrains Mono',ui-monospace,monospace;
      --sidebar-w:300px;
      --safe-bottom:env(safe-area-inset-bottom,0px);
      --safe-top:env(safe-area-inset-top,0px);
    }
    html,body{font-family:var(--font);background:var(--bg);color:var(--text);height:100%;overflow:hidden;-webkit-font-smoothing:antialiased;}

    /* === PAIRING SCREEN === */
    #pairing{display:flex;flex-direction:column;align-items:center;justify-content:center;min-height:100vh;padding:32px 20px 40px;overflow-y:auto;background:radial-gradient(ellipse at 50% 0%,rgba(200,155,60,0.06) 0%,transparent 60%);}
    .pair-logo{width:64px;height:64px;border-radius:18px;background:linear-gradient(135deg,var(--gold),#a07830);display:flex;align-items:center;justify-content:center;font-size:28px;margin-bottom:20px;box-shadow:0 8px 32px rgba(200,155,60,0.2);}
    #pairing h1{font-size:26px;font-weight:700;letter-spacing:-0.5px;margin-bottom:6px;}
    #pairing p{color:var(--text2);margin-bottom:24px;text-align:center;font-size:14px;line-height:1.5;}
    .pin-row{display:flex;gap:8px;margin-bottom:20px;}
    .pin-digit{width:48px;height:56px;font-size:24px;text-align:center;border:2px solid var(--border2);border-radius:var(--radius-sm);background:var(--surface-solid);color:var(--text);outline:none;font-family:var(--mono);font-weight:600;transition:border-color 0.2s;}
    .pin-digit:focus{border-color:var(--gold);box-shadow:0 0 0 3px var(--gold-dim);}
    #pairing button{padding:14px 48px;font-size:15px;font-weight:600;border:none;border-radius:var(--radius);background:linear-gradient(135deg,var(--gold),#a07830);color:#111;cursor:pointer;transition:transform 0.15s,box-shadow 0.15s;letter-spacing:0.3px;}
    #pairing button:hover{transform:translateY(-1px);box-shadow:0 6px 20px rgba(200,155,60,0.3);}
    #pairing button:active{transform:translateY(0);}
    #pairing .error{color:var(--red);margin-top:12px;font-size:13px;min-height:18px;}
    .fingerprint-box{margin-top:32px;padding:14px 18px;border:1px solid var(--border2);border-radius:var(--radius);max-width:340px;width:100%;text-align:center;background:var(--surface);backdrop-filter:blur(20px);-webkit-backdrop-filter:blur(20px);}
    .fingerprint-label{font-size:10px;color:var(--text3);text-transform:uppercase;letter-spacing:1px;margin-bottom:8px;font-weight:600;}
    .fingerprint-value{font-size:10px;font-family:var(--mono);word-break:break-all;color:var(--gold);line-height:1.6;user-select:all;-webkit-user-select:all;}
    .fingerprint-hint{font-size:11px;color:var(--text2);margin-top:10px;line-height:1.5;}
    .cert-warning-info{margin-top:16px;padding:12px 16px;background:var(--surface2);backdrop-filter:blur(12px);-webkit-backdrop-filter:blur(12px);border-radius:var(--radius-sm);font-size:11px;color:var(--text2);max-width:340px;width:100%;text-align:left;line-height:1.6;border:1px solid var(--border);}
    .cert-warning-info b{color:var(--text);}

    /* === APP LAYOUT === */
    #app{display:none;height:100vh;height:100dvh;flex-direction:column;}
    #app.active{display:flex;}

    /* === HEADER === */
    .header{padding:10px 16px;padding-top:calc(10px + var(--safe-top));background:var(--surface);backdrop-filter:blur(20px);-webkit-backdrop-filter:blur(20px);border-bottom:1px solid var(--border);display:flex;align-items:center;gap:10px;z-index:50;flex-shrink:0;}
    .header h2{font-size:15px;font-weight:600;flex:1;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;letter-spacing:-0.2px;}
    .conn-dot{width:7px;height:7px;border-radius:50%;flex-shrink:0;transition:background 0.3s;}
    .conn-dot.connected{background:var(--green);box-shadow:0 0 6px var(--green);}
    .conn-dot.disconnected{background:var(--red);box-shadow:0 0 6px var(--red);}
    .conn-dot.connecting{background:var(--orange);animation:pulse 1.5s infinite;}
    @keyframes pulse{0%,100%{opacity:1;}50%{opacity:0.4;}}
    .status-pill{font-size:10px;padding:3px 10px;border-radius:20px;font-weight:600;letter-spacing:0.3px;flex-shrink:0;transition:all 0.3s;}
    .status-pill.processing{background:var(--gold-dim);color:var(--gold);border:1px solid var(--gold-glow);}
    .status-pill.idle{background:var(--surface2);color:var(--text3);border:1px solid var(--border);}
    .menu-btn{background:none;border:none;color:var(--text2);font-size:18px;cursor:pointer;padding:6px;border-radius:8px;transition:background 0.15s;-webkit-tap-highlight-color:transparent;}
    .menu-btn:hover{background:var(--surface2);}

    /* === SIDEBAR === */
    .sidebar-overlay{display:none;position:fixed;top:0;left:0;width:100%;height:100%;background:rgba(0,0,0,0.6);backdrop-filter:blur(4px);-webkit-backdrop-filter:blur(4px);z-index:99;opacity:0;transition:opacity 0.3s;}
    .sidebar-overlay.open{display:block;opacity:1;}
    #sidebar{position:fixed;top:0;left:0;width:var(--sidebar-w);max-width:85vw;height:100%;background:var(--bg2);z-index:100;transform:translateX(-100%);transition:transform 0.3s cubic-bezier(0.4,0,0.2,1);display:flex;flex-direction:column;border-right:1px solid var(--border);}
    #sidebar.open{transform:translateX(0);}
    .sidebar-header{display:flex;justify-content:space-between;align-items:center;padding:16px;padding-top:calc(16px + var(--safe-top));border-bottom:1px solid var(--border);flex-shrink:0;}
    .sidebar-header h3{font-size:14px;font-weight:600;color:var(--text2);text-transform:uppercase;letter-spacing:0.8px;}
    .close-btn{background:none;border:none;color:var(--text2);font-size:22px;cursor:pointer;padding:4px 8px;border-radius:6px;line-height:1;-webkit-tap-highlight-color:transparent;}
    .close-btn:hover{background:var(--surface2);}
    .new-conv-btn{margin:12px 16px;padding:10px;border:1px dashed var(--border2);border-radius:var(--radius-sm);background:transparent;color:var(--text2);font-size:13px;font-weight:500;cursor:pointer;transition:all 0.2s;text-align:center;-webkit-tap-highlight-color:transparent;}
    .new-conv-btn:hover{border-color:var(--gold);color:var(--gold);background:var(--gold-dim);}
    #conv-list{flex:1;overflow-y:auto;padding:8px;-webkit-overflow-scrolling:touch;}
    .conv-item{padding:10px 12px;border-radius:var(--radius-sm);margin-bottom:2px;cursor:pointer;transition:background 0.15s;-webkit-tap-highlight-color:transparent;}
    .conv-item:hover{background:var(--surface2);}
    .conv-item.active{background:var(--gold-dim);border:1px solid var(--gold-glow);}
    .conv-item .title{font-size:13px;font-weight:500;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;}
    .conv-item .preview{font-size:11px;color:var(--text3);white-space:nowrap;overflow:hidden;text-overflow:ellipsis;margin-top:3px;}

    /* === MESSAGES === */
    .messages{flex:1;overflow-y:auto;padding:16px;padding-bottom:8px;-webkit-overflow-scrolling:touch;scroll-behavior:smooth;}
    .msg{margin-bottom:12px;max-width:88%;animation:msgIn 0.2s ease-out;}
    @keyframes msgIn{from{opacity:0;transform:translateY(6px);}to{opacity:1;transform:none;}}
    .msg.user{margin-left:auto;}
    .msg .bubble{padding:10px 14px;border-radius:var(--radius);font-size:14px;line-height:1.65;word-wrap:break-word;overflow-wrap:break-word;}
    .msg.user .bubble{background:linear-gradient(135deg,var(--blue),#4070d0);color:#fff;border-bottom-right-radius:4px;}
    .msg.assistant .bubble{background:var(--surface);border:1px solid var(--border);border-bottom-left-radius:4px;backdrop-filter:blur(8px);-webkit-backdrop-filter:blur(8px);}
    .msg.system .bubble{background:transparent;color:var(--text3);font-style:italic;text-align:center;font-size:12px;}
    .msg.tool .bubble{background:var(--code-bg);border:1px solid var(--code-border);font-size:12px;font-family:var(--mono);color:var(--text2);border-radius:var(--radius-sm);}
    .msg .meta{font-size:10px;color:var(--text3);margin-top:4px;padding:0 4px;}
    .msg.user .meta{text-align:right;}

    /* Markdown inside bubbles */
    .bubble p{margin-bottom:8px;}
    .bubble p:last-child{margin-bottom:0;}
    .bubble strong{font-weight:600;color:#fff;}
    .msg.assistant .bubble strong{color:var(--text);}
    .bubble em{font-style:italic;color:var(--text2);}
    .bubble a{color:var(--blue);text-decoration:underline;}
    .bubble ul,.bubble ol{padding-left:20px;margin:6px 0;}
    .bubble li{margin-bottom:3px;}
    .bubble blockquote{border-left:3px solid var(--gold);padding-left:12px;margin:8px 0;color:var(--text2);font-style:italic;}
    .bubble hr{border:none;border-top:1px solid var(--border2);margin:10px 0;}
    .bubble table{width:100%;border-collapse:collapse;margin:8px 0;font-size:12px;}
    .bubble th,.bubble td{border:1px solid var(--border2);padding:6px 8px;text-align:left;}
    .bubble th{background:var(--surface2);font-weight:600;font-size:11px;text-transform:uppercase;letter-spacing:0.3px;color:var(--text2);}
    .bubble code:not(pre code){background:var(--code-bg);border:1px solid var(--code-border);padding:1px 5px;border-radius:4px;font-family:var(--mono);font-size:0.88em;}

    /* Code blocks */
    .code-block{position:relative;margin:8px 0;border-radius:var(--radius-sm);overflow:hidden;border:1px solid var(--code-border);background:rgba(0,0,0,0.5);}
    .code-header{display:flex;align-items:center;justify-content:space-between;padding:6px 12px;background:rgba(255,255,255,0.03);border-bottom:1px solid var(--code-border);font-size:11px;color:var(--text3);}
    .code-lang{font-family:var(--mono);font-weight:500;text-transform:lowercase;}
    .copy-btn{background:none;border:1px solid var(--border2);color:var(--text3);font-size:11px;padding:2px 8px;border-radius:4px;cursor:pointer;font-family:var(--font);transition:all 0.15s;}
    .copy-btn:hover{border-color:var(--gold);color:var(--gold);}
    .copy-btn.copied{border-color:var(--green);color:var(--green);}
    .code-block pre{margin:0;padding:12px;overflow-x:auto;-webkit-overflow-scrolling:touch;font-size:12.5px;line-height:1.55;}
    .code-block pre code{font-family:var(--mono);color:var(--text);background:none;border:none;padding:0;}

    /* Syntax highlighting tokens */
    .hl-kw{color:#C678DD;}
    .hl-str{color:#98C379;}
    .hl-num{color:#D19A66;}
    .hl-cm{color:#5C6370;font-style:italic;}
    .hl-fn{color:#61AFEF;}
    .hl-op{color:#56B6C2;}
    .hl-type{color:#E5C07B;}
    .hl-attr{color:#D19A66;}
    .hl-tag{color:#E06C75;}
    .hl-punct{color:#ABB2BF;}

    /* === TYPING INDICATOR === */
    .typing-indicator{padding:8px 16px;display:none;align-items:center;gap:8px;flex-shrink:0;}
    .typing-indicator.active{display:flex;}
    .typing-dots{display:flex;gap:4px;align-items:center;}
    .typing-dots span{width:6px;height:6px;border-radius:50%;background:var(--gold);opacity:0.4;animation:typingDot 1.4s infinite;}
    .typing-dots span:nth-child(2){animation-delay:0.2s;}
    .typing-dots span:nth-child(3){animation-delay:0.4s;}
    @keyframes typingDot{0%,60%,100%{opacity:0.4;transform:scale(1);}30%{opacity:1;transform:scale(1.2);}}
    .typing-text{font-size:11px;color:var(--text3);font-family:var(--mono);}

    /* === STREAMING BAR === */
    .streaming-bar{padding:6px 16px;font-size:11px;color:var(--gold);font-family:var(--mono);background:var(--surface);border-top:1px solid var(--border);display:none;flex-shrink:0;letter-spacing:0.2px;}

    /* === INPUT === */
    .input-bar{padding:8px 12px;padding-bottom:calc(8px + var(--safe-bottom));background:var(--surface);backdrop-filter:blur(20px);-webkit-backdrop-filter:blur(20px);border-top:1px solid var(--border);display:flex;gap:8px;align-items:flex-end;flex-shrink:0;}
    .input-bar textarea{flex:1;padding:10px 14px;border:1px solid var(--border2);border-radius:var(--radius);background:var(--bg);color:var(--text);font-size:15px;font-family:var(--font);resize:none;outline:none;max-height:120px;min-height:44px;line-height:1.45;transition:border-color 0.2s;}
    .input-bar textarea:focus{border-color:var(--gold);box-shadow:0 0 0 3px var(--gold-dim);}
    .input-bar textarea::placeholder{color:var(--text3);}
    .send-btn{width:44px;height:44px;border:none;border-radius:50%;background:linear-gradient(135deg,var(--gold),#a07830);color:#111;font-size:18px;cursor:pointer;display:flex;align-items:center;justify-content:center;flex-shrink:0;transition:transform 0.15s,box-shadow 0.15s,opacity 0.15s;-webkit-tap-highlight-color:transparent;}
    .send-btn:hover{transform:scale(1.05);box-shadow:0 4px 16px rgba(200,155,60,0.3);}
    .send-btn:active{transform:scale(0.95);}
    .send-btn:disabled{opacity:0.3;cursor:default;transform:none;box-shadow:none;}
    .send-btn.cancel{background:linear-gradient(135deg,var(--red),#c03030);color:#fff;}

    /* === TOAST === */
    .toast-container{position:fixed;top:20px;right:20px;z-index:200;display:flex;flex-direction:column;gap:8px;pointer-events:none;}
    .toast{padding:10px 16px;border-radius:var(--radius-sm);font-size:13px;background:var(--surface);border:1px solid var(--border);backdrop-filter:blur(20px);-webkit-backdrop-filter:blur(20px);color:var(--text);animation:toastIn 0.3s ease-out;box-shadow:0 8px 24px rgba(0,0,0,0.3);}
    .toast.error{border-color:rgba(239,68,68,0.3);color:var(--red);}
    .toast.success{border-color:rgba(74,222,128,0.3);color:var(--green);}
    @keyframes toastIn{from{opacity:0;transform:translateY(-10px);}to{opacity:1;transform:none;}}
    @keyframes toastOut{from{opacity:1;transform:none;}to{opacity:0;transform:translateY(-10px);}}

    /* === EMPTY STATE === */
    .empty{display:flex;flex-direction:column;align-items:center;justify-content:center;height:100%;color:var(--text3);text-align:center;padding:20px;}
    .empty-icon{font-size:48px;margin-bottom:16px;opacity:0.3;}
    .empty h3{font-size:18px;margin-bottom:6px;color:var(--text2);font-weight:600;}
    .empty p{font-size:13px;line-height:1.5;}

    /* === RECONNECT BANNER === */
    .reconnect-banner{display:none;padding:8px 16px;background:rgba(239,68,68,0.1);border-bottom:1px solid rgba(239,68,68,0.2);color:var(--red);font-size:12px;text-align:center;flex-shrink:0;}
    .reconnect-banner.active{display:block;}

    /* === RESPONSIVE === */
    @media (min-width:768px){
      #sidebar{position:relative;transform:none;width:var(--sidebar-w);flex-shrink:0;border-right:1px solid var(--border);}
      .sidebar-overlay{display:none !important;}
      #app.active{flex-direction:row;}
      .main-col{display:flex;flex-direction:column;flex:1;min-width:0;}
      .menu-btn{display:none;}
      .close-btn{display:none;}
      .messages{padding:20px 24px;}
      .msg{max-width:70%;}
    }
    @media (max-width:767px){
      .main-col{display:flex;flex-direction:column;flex:1;min-width:0;width:100%;}
    }
    </style>
    </head>
    <body>

    <!-- Toast container -->
    <div class="toast-container" id="toast-container"></div>

    <!-- Pairing Screen -->
    <div id="pairing">
      <div class="pair-logo">B</div>
      <h1>Biscuits</h1>
      <p>Enter the 6-digit PIN shown on your Mac</p>
      <div class="pin-row" id="pin-row"></div>
      <button onclick="submitPIN()">Connect</button>
      <div class="error" id="pair-error"></div>

      <div class="fingerprint-box">
        <div class="fingerprint-label">Certificate Fingerprint (SHA-256)</div>
        <div class="fingerprint-value" id="cert-fingerprint">Loading&hellip;</div>
        <div class="fingerprint-hint">Confirm this matches the value in <b>Settings &rarr; Local Network Access</b> on your Mac.</div>
      </div>

      <div class="cert-warning-info">
        <b>Security warning expected.</b> This uses a self-signed certificate for encryption. Tap <b>Advanced</b> &rarr; <b>Proceed</b> (or <b>Visit this website</b> on iOS), then verify the fingerprint above.
      </div>
    </div>

    <!-- Main App -->
    <div id="app">
      <div id="sidebar">
        <div class="sidebar-header">
          <h3>Conversations</h3>
          <button class="close-btn" onclick="toggleSidebar()">&times;</button>
        </div>
        <button class="new-conv-btn" onclick="newConversation()">+ New Conversation</button>
        <div id="conv-list"></div>
      </div>

      <div class="sidebar-overlay" id="sidebar-overlay" onclick="toggleSidebar()"></div>

      <div class="main-col">
        <div class="header">
          <button class="menu-btn" onclick="toggleSidebar()">&#9776;</button>
          <h2 id="app-title">Biscuits</h2>
          <div class="conn-dot disconnected" id="conn-dot" title="Disconnected"></div>
          <span class="status-pill idle" id="status-badge">Idle</span>
        </div>

        <div class="reconnect-banner" id="reconnect-banner">Connection lost. Reconnecting&hellip;</div>

        <div class="messages" id="messages">
          <div class="empty" id="empty-state">
            <div class="empty-icon">&#128172;</div>
            <h3>Start a conversation</h3>
            <p>Type a message below to begin</p>
          </div>
        </div>

        <div class="typing-indicator" id="typing-indicator">
          <div class="typing-dots"><span></span><span></span><span></span></div>
          <span class="typing-text" id="typing-text">Thinking&hellip;</span>
        </div>

        <div class="streaming-bar" id="streaming-bar"></div>

        <div class="input-bar">
          <textarea id="msg-input" rows="1" placeholder="Message Biscuits&hellip;" onkeydown="handleKey(event)" oninput="autoGrow(this)"></textarea>
          <button class="send-btn" id="send-btn" onclick="sendOrCancel()" disabled>&#9650;</button>
        </div>
      </div>
    </div>

    <script>
    // === STATE ===
    let ws=null,token=localStorage.getItem('biscuits_token'),isProcessing=false;
    let currentMessages=[],conversations=[],activeConvID=null;
    let wsConnState='disconnected',reconnectTimer=null,reconnectDelay=1000;
    let userScrolledUp=false,streamingText='';

    // === INIT ===
    if(token){initApp();}else{document.getElementById('pairing').style.display='flex';createPinInputs();loadFingerprint();}

    // === PIN INPUT ===
    function createPinInputs(){
      const row=document.getElementById('pin-row');
      for(let i=0;i<6;i++){
        const inp=document.createElement('input');
        inp.type='text';inp.inputMode='numeric';inp.pattern='[0-9]*';inp.maxLength=1;
        inp.className='pin-digit';inp.dataset.idx=i;inp.autocomplete='off';
        inp.addEventListener('input',function(e){
          this.value=this.value.replace(/[^0-9]/g,'');
          if(this.value&&i<5)row.children[i+1].focus();
        });
        inp.addEventListener('keydown',function(e){
          if(e.key==='Backspace'&&!this.value&&i>0){row.children[i-1].focus();row.children[i-1].value='';}
          if(e.key==='Enter'){submitPIN();}
        });
        inp.addEventListener('paste',function(e){
          e.preventDefault();
          const paste=(e.clipboardData||window.clipboardData).getData('text').replace(/[^0-9]/g,'').slice(0,6);
          for(let j=0;j<paste.length&&j<6;j++){row.children[j].value=paste[j];}
          if(paste.length>=6)submitPIN();else if(paste.length>0)row.children[Math.min(paste.length,5)].focus();
        });
        row.appendChild(inp);
      }
      row.children[0].focus();
    }

    function getPIN(){
      const row=document.getElementById('pin-row');
      let pin='';for(let i=0;i<6;i++)pin+=row.children[i].value;return pin;
    }

    function loadFingerprint(){
      fetch('/api/status').then(r=>r.json()).then(resp=>{
        const fp=(resp&&resp.certFingerprint)||(resp&&resp.data&&resp.data.certFingerprint);
        const el=document.getElementById('cert-fingerprint');
        if(fp&&el)el.textContent=fp;else if(el)el.textContent='Unavailable';
      }).catch(()=>{const el=document.getElementById('cert-fingerprint');if(el)el.textContent='Unavailable';});
    }

    function submitPIN(){
      const pin=getPIN();
      if(pin.length!==6){document.getElementById('pair-error').textContent='Enter all 6 digits';return;}
      document.getElementById('pair-error').textContent='';
      const ua=navigator.userAgent;
      const name=ua.includes('iPhone')?'iPhone':ua.includes('iPad')?'iPad':ua.includes('Android')?'Android':'Browser';
      fetch('/api/pair',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({pin:pin,deviceName:name})})
      .then(r=>r.json()).then(resp=>{
        if(resp.data&&resp.data.success&&resp.data.token){
          token=resp.data.token;localStorage.setItem('biscuits_token',token);
          document.getElementById('pairing').style.display='none';initApp();
        }else{
          document.getElementById('pair-error').textContent='Wrong PIN. Try again.';
          const row=document.getElementById('pin-row');for(let i=0;i<6;i++)row.children[i].value='';row.children[0].focus();
        }
      }).catch(()=>{document.getElementById('pair-error').textContent='Connection failed.';});
    }

    // === APP INIT ===
    function initApp(){
      document.getElementById('app').classList.add('active');
      document.getElementById('pairing').style.display='none';
      connectWS();
      // Smart scroll detection
      const mc=document.getElementById('messages');
      mc.addEventListener('scroll',()=>{
        const threshold=80;
        userScrolledUp=(mc.scrollHeight-mc.scrollTop-mc.clientHeight)>threshold;
      });
      // Enable/disable send button based on input
      document.getElementById('msg-input').addEventListener('input',updateSendButton);
    }

    function updateSendButton(){
      const btn=document.getElementById('send-btn');
      const inp=document.getElementById('msg-input');
      if(isProcessing){btn.disabled=false;}
      else{btn.disabled=!inp.value.trim();}
    }

    // === WEBSOCKET ===
    function connectWS(){
      if(ws&&(ws.readyState===0||ws.readyState===1))return;
      setConnState('connecting');
      const proto=location.protocol==='https:'?'wss:':'ws:';
      ws=new WebSocket(proto+'//'+location.host+'/ws?token='+encodeURIComponent(token));
      ws.onopen=()=>{
        setConnState('connected');reconnectDelay=1000;
        ws.send(JSON.stringify({type:'requestConversationList',data:{}}));
      };
      ws.onmessage=(e)=>{try{handleServerMessage(JSON.parse(e.data));}catch(ex){}};
      ws.onclose=(e)=>{
        setConnState('disconnected');
        if(e.code===1008){token=null;localStorage.removeItem('biscuits_token');location.reload();return;}
        scheduleReconnect();
      };
      ws.onerror=()=>{};
    }

    function scheduleReconnect(){
      if(reconnectTimer)return;
      reconnectTimer=setTimeout(()=>{reconnectTimer=null;connectWS();},reconnectDelay);
      reconnectDelay=Math.min(reconnectDelay*1.5,30000);
    }

    function setConnState(state){
      wsConnState=state;
      const dot=document.getElementById('conn-dot');
      const banner=document.getElementById('reconnect-banner');
      dot.className='conn-dot '+state;dot.title=state.charAt(0).toUpperCase()+state.slice(1);
      if(state==='disconnected'||state==='connecting'){banner.classList.add('active');}
      else{banner.classList.remove('active');}
    }

    // === SERVER MESSAGES ===
    function handleServerMessage(msg){
      switch(msg.type){
        case 'conversationList':
          conversations=msg.data||[];renderConversationList();break;
        case 'conversationDetail':
          if(msg.data){activeConvID=msg.data.id;currentMessages=msg.data.messages||[];renderMessages();}break;
        case 'messageAdded':
          if(msg.data&&msg.data.message){currentMessages.push(msg.data.message);renderMessages();}break;
        case 'streamingDelta':
          if(msg.data)updateStreaming(msg.data.text,msg.data.tokensPerSecond,msg.data.outputTokens,msg.data.elapsedSeconds);break;
        case 'agentStatus':
          if(msg.data){
            isProcessing=msg.data.isProcessing;updateStatusUI();
            if(msg.data.assistantName)document.getElementById('app-title').textContent=msg.data.assistantName;
            if(!isProcessing){hideStreaming();hideTyping();}
          }break;
        case 'pairingResponse':break;
        case 'error':
          showToast(msg.data?.message||'An error occurred','error');break;
      }
    }

    // === CONVERSATIONS ===
    function renderConversationList(){
      const list=document.getElementById('conv-list');
      if(!conversations.length){list.innerHTML='<p style="color:var(--text3);font-size:12px;padding:12px;text-align:center">No conversations yet</p>';return;}
      list.innerHTML=conversations.map(c=>`
        <div class="conv-item ${c.id===activeConvID?'active':''}" onclick="selectConversation('${c.id}')">
          <div class="title">${esc(c.title||'Untitled')}</div>
          <div class="preview">${esc(c.preview||'')}</div>
        </div>`).join('');
    }

    function selectConversation(id){
      activeConvID=id;closeSidebar();renderConversationList();
      if(ws&&ws.readyState===1)ws.send(JSON.stringify({type:'selectConversation',data:{conversationID:id}}));
    }

    function newConversation(){
      activeConvID=null;currentMessages=[];renderMessages();closeSidebar();
      document.getElementById('msg-input').focus();
    }

    // === MESSAGES ===
    function renderMessages(){
      const c=document.getElementById('messages'),empty=document.getElementById('empty-state');
      if(!currentMessages.length){empty.style.display='flex';c.innerHTML='';c.appendChild(empty);return;}
      empty.style.display='none';
      c.innerHTML=currentMessages.map(m=>{
        const role=m.role||'assistant';
        let html='';
        if(role==='tool'){
          const isErr=m.toolResult&&m.toolResult.isError;
          html='<div class="msg tool"><div class="bubble">'+(isErr?'&#9888; ':'&#10003; ')+esc((m.text||'').substring(0,300))+'</div></div>';
        }else if(role==='user'){
          html='<div class="msg user"><div class="bubble">'+esc(m.text||'')+'</div>'+metaHTML(m)+'</div>';
        }else{
          html='<div class="msg assistant"><div class="bubble">'+renderMarkdown(m.text||'')+'</div>'+metaHTML(m)+'</div>';
        }
        return html;
      }).join('');
      if(!userScrolledUp)c.scrollTop=c.scrollHeight;
    }

    function metaHTML(m){
      if(!m.metadata)return '';
      let parts=[];
      if(m.metadata.modelUsed)parts.push(m.metadata.modelUsed);
      if(m.metadata.tokensUsed)parts.push(m.metadata.tokensUsed+' tok');
      return parts.length?'<div class="meta">'+parts.join(' &#183; ')+'</div>':'';
    }

    // === MARKDOWN RENDERER ===
    function renderMarkdown(text){
      if(!text)return '';
      // Code blocks first (fenced)
      let html=text.replace(/```(\\w*)\\n([\\s\\S]*?)```/g,(m,lang,code)=>{
        const langLabel=lang||'text';
        const highlighted=highlightSyntax(code.replace(/\\n$/,''),langLabel);
        return '<div class="code-block"><div class="code-header"><span class="code-lang">'+esc(langLabel)+'</span><button class="copy-btn" onclick="copyCode(this)">Copy</button></div><pre><code>'+highlighted+'</code></pre></div>';
      });
      // Inline code (must not be inside a code block already)
      // BUG FIX (CRITICAL): HTML-escape inline code content to prevent XSS.
      html=html.replace(/`([^`]+)`/g,(m,c)=>'<code>'+esc(c)+'</code>');
      // Tables
      html=html.replace(/(\\|.+\\|\\n)(\\|[-| :]+\\|\\n)((?:\\|.+\\|\\n?)*)/g,(m,headerRow,sepRow,bodyRows)=>{
        const headers=headerRow.trim().split('|').filter(c=>c.trim());
        const rows=bodyRows.trim().split('\\n').filter(r=>r.trim());
        let t='<table><thead><tr>'+headers.map(h=>'<th>'+esc(h.trim())+'</th>').join('')+'</tr></thead><tbody>';
        rows.forEach(r=>{const cells=r.split('|').filter(c=>c.trim());t+='<tr>'+cells.map(c=>'<td>'+esc(c.trim())+'</td>').join('')+'</tr>';});
        return t+'</tbody></table>';
      });
      // Blockquotes
      html=html.replace(/^> (.+)$/gm,'<blockquote>$1</blockquote>');
      // Headers
      html=html.replace(/^### (.+)$/gm,'<strong style="font-size:14px">$1</strong>');
      html=html.replace(/^## (.+)$/gm,'<strong style="font-size:15px">$1</strong>');
      html=html.replace(/^# (.+)$/gm,'<strong style="font-size:16px">$1</strong>');
      // Bold & italic
      html=html.replace(/\\*\\*(.+?)\\*\\*/g,'<strong>$1</strong>');
      html=html.replace(/(?<![*])\\*([^*]+)\\*(?![*])/g,'<em>$1</em>');
      html=html.replace(/__(.+?)__/g,'<strong>$1</strong>');
      html=html.replace(/(?<!_)_([^_]+)_(?!_)/g,'<em>$1</em>');
      // Strikethrough
      html=html.replace(/~~(.+?)~~/g,'<s>$1</s>');
      // Links
      // BUG FIX (CRITICAL): validate href protocol (http/https/mailto only)
      // and escape link text to prevent stored XSS via javascript: URLs
      // and HTML injection in link text.
      html=html.replace(/\\[([^\\]]+)\\]\\(([^)]+)\\)/g,(m,text,url)=>{const u=url.trim().toLowerCase();if(u.startsWith('http://')||u.startsWith('https://')||u.startsWith('mailto:'))return '<a href="'+esc(url)+'" target="_blank" rel="noopener">'+esc(text)+'</a>';return esc(text);});
      // Horizontal rules
      html=html.replace(/^---$/gm,'<hr>');
      // Unordered lists
      html=html.replace(/^[\\-*] (.+)$/gm,'<li>$1</li>');
      html=html.replace(/(<li>.*<\\/li>\\n?)+/g,'<ul>$&</ul>');
      // Ordered lists
      html=html.replace(/^\\d+\\. (.+)$/gm,'<li>$1</li>');
      // Paragraphs (double newlines)
      html=html.replace(/\\n\\n/g,'</p><p>');
      // Single newlines to <br> (outside code blocks / pre)
      html=html.replace(/\\n/g,'<br>');
      return '<p>'+html+'</p>';
    }

    // === SYNTAX HIGHLIGHTING ===
    function highlightSyntax(code,lang){
      const escaped=esc(code);
      // Language-specific keyword sets
      const kwSets={
        javascript:'\\\\b(const|let|var|function|return|if|else|for|while|do|switch|case|break|continue|try|catch|throw|new|class|extends|import|export|default|from|async|await|yield|typeof|instanceof|in|of|this|null|undefined|true|false)\\\\b',
        typescript:'\\\\b(const|let|var|function|return|if|else|for|while|do|switch|case|break|continue|try|catch|throw|new|class|extends|import|export|default|from|async|await|yield|typeof|instanceof|in|of|this|null|undefined|true|false|type|interface|enum|implements|abstract|readonly|as|is|keyof|never|unknown|any|void)\\\\b',
        python:'\\\\b(def|class|return|if|elif|else|for|while|try|except|finally|raise|import|from|as|with|yield|lambda|pass|break|continue|and|or|not|in|is|None|True|False|self|async|await|global|nonlocal)\\\\b',
        swift:'\\\\b(func|class|struct|enum|protocol|extension|var|let|if|else|guard|switch|case|for|while|repeat|do|try|catch|throw|return|import|self|Self|nil|true|false|async|await|actor|some|any|where|init|deinit|super|override|final|static|private|public|internal|fileprivate|open|weak|unowned|lazy|mutating)\\\\b',
        rust:'\\\\b(fn|let|mut|if|else|for|while|loop|match|return|use|mod|pub|struct|enum|impl|trait|where|self|Self|true|false|as|in|ref|move|async|await|unsafe|extern|crate|super|type|const|static|dyn|Box|Vec|String|Option|Result|Some|None|Ok|Err)\\\\b',
        go:'\\\\b(func|var|const|type|struct|interface|map|chan|go|select|switch|case|default|if|else|for|range|return|break|continue|defer|import|package|nil|true|false|error|string|int|bool|byte|rune|float64|float32|int64|int32|uint|make|len|cap|append|delete|close|new|panic|recover)\\\\b',
        java:'\\\\b(public|private|protected|static|final|abstract|class|interface|extends|implements|new|return|if|else|for|while|do|switch|case|break|continue|try|catch|finally|throw|throws|import|package|this|super|null|true|false|void|int|long|double|float|boolean|char|byte|short|String|var|enum|record|sealed|permits)\\\\b',
        html:'',css:'',json:'',bash:'\\\\b(if|then|else|elif|fi|for|while|do|done|case|esac|function|return|echo|exit|export|source|local|readonly|set|unset|shift|test|true|false)\\\\b',
        sql:'\\\\b(SELECT|FROM|WHERE|INSERT|UPDATE|DELETE|CREATE|DROP|ALTER|TABLE|INDEX|JOIN|LEFT|RIGHT|INNER|OUTER|ON|AND|OR|NOT|IN|LIKE|ORDER|BY|GROUP|HAVING|LIMIT|OFFSET|SET|VALUES|INTO|AS|DISTINCT|COUNT|SUM|AVG|MIN|MAX|NULL|IS|BETWEEN|EXISTS|UNION|ALL|CASE|WHEN|THEN|ELSE|END|PRIMARY|KEY|FOREIGN|REFERENCES|CONSTRAINT|DEFAULT|CHECK|UNIQUE)\\\\b',
      };
      const aliases={js:'javascript',ts:'typescript',py:'python',rb:'ruby',sh:'bash',shell:'bash',zsh:'bash',jsx:'javascript',tsx:'typescript'};
      const resolved=aliases[lang]||lang;
      let result=escaped;
      // Comments (single-line)
      result=result.replace(/(\\/{2}.*?)(<br>|$)/g,'<span class="hl-cm">$1</span>$2');
      result=result.replace(/(#(?!include|define|ifdef|ifndef|endif|pragma).*?)(<br>|$)/g,'<span class="hl-cm">$1</span>$2');
      // Strings
      result=result.replace(/(&quot;(?:[^&]|&(?!quot;))*?&quot;)/g,'<span class="hl-str">$1</span>');
      result=result.replace(/('(?:[^'\\\\]|\\\\.)*?')/g,'<span class="hl-str">$1</span>');
      // Numbers
      result=result.replace(/\\b(\\d+\\.?\\d*(?:e[+-]?\\d+)?)\\b/g,'<span class="hl-num">$1</span>');
      // Keywords
      const kw=kwSets[resolved];
      if(kw){try{result=result.replace(new RegExp(kw,'g'),'<span class="hl-kw">$1</span>');}catch(e){}}
      // Function calls
      result=result.replace(/\\b([a-zA-Z_]\\w*)\\s*\\(/g,'<span class="hl-fn">$1</span>(');
      return result;
    }

    // === COPY CODE ===
    function copyCode(btn){
      const pre=btn.closest('.code-block').querySelector('pre code');
      const text=pre.textContent||pre.innerText;
      navigator.clipboard.writeText(text).then(()=>{
        btn.textContent='Copied!';btn.classList.add('copied');
        setTimeout(()=>{btn.textContent='Copy';btn.classList.remove('copied');},2000);
      }).catch(()=>{showToast('Copy failed','error');});
    }

    // === STREAMING ===
    function updateStreaming(text,tokPS,tokens,elapsed){
      if(!text)return;
      streamingText=text;
      const bar=document.getElementById('streaming-bar');
      bar.style.display='block';
      let info=[];
      if(tokPS&&tokPS>0)info.push(tokPS.toFixed(1)+' tok/s');
      if(tokens&&tokens>0)info.push(tokens+' tokens');
      if(elapsed&&elapsed>0)info.push(elapsed.toFixed(1)+'s');
      bar.textContent=info.join(' \\u00B7 ')||'Generating...';

      showTyping(info.join(' \\u00B7 ')||'Generating...');

      // Show streaming text as temporary last message
      const c=document.getElementById('messages');
      let el=document.getElementById('stream-msg');
      if(!el){
        el=document.createElement('div');el.id='stream-msg';el.className='msg assistant';
        el.innerHTML='<div class="bubble"></div>';c.appendChild(el);
      }
      el.querySelector('.bubble').innerHTML=renderMarkdown(text);
      if(!userScrolledUp)c.scrollTop=c.scrollHeight;
    }

    function hideStreaming(){
      document.getElementById('streaming-bar').style.display='none';
      const el=document.getElementById('stream-msg');if(el)el.remove();
      streamingText='';
    }

    // === TYPING INDICATOR ===
    function showTyping(info){
      const ti=document.getElementById('typing-indicator');
      ti.classList.add('active');
      document.getElementById('typing-text').textContent=info||'Thinking...';
    }
    function hideTyping(){document.getElementById('typing-indicator').classList.remove('active');}

    // === STATUS UI ===
    function updateStatusUI(){
      const badge=document.getElementById('status-badge');
      const btn=document.getElementById('send-btn');
      if(isProcessing){
        badge.textContent='Working...';badge.className='status-pill processing';
        btn.innerHTML='&#9632;';btn.classList.add('cancel');btn.disabled=false;
        showTyping('Processing...');
      }else{
        badge.textContent='Idle';badge.className='status-pill idle';
        btn.innerHTML='&#9650;';btn.classList.remove('cancel');
        updateSendButton();hideTyping();
      }
    }

    // === SEND / CANCEL ===
    function sendOrCancel(){
      if(isProcessing){
        if(ws&&ws.readyState===1)ws.send(JSON.stringify({type:'cancelRequest',data:{}}));
        return;
      }
      const input=document.getElementById('msg-input');
      const text=input.value.trim();if(!text)return;
      currentMessages.push({role:'user',text:text,timestamp:new Date().toISOString()});
      renderMessages();input.value='';autoGrow(input);updateSendButton();
      if(ws&&ws.readyState===1)ws.send(JSON.stringify({type:'sendMessage',data:{conversationID:activeConvID,text:text}}));
    }

    function handleKey(e){
      if(e.key==='Enter'&&!e.shiftKey){e.preventDefault();sendOrCancel();}
    }

    function autoGrow(el){el.style.height='auto';el.style.height=Math.min(el.scrollHeight,120)+'px';}

    // === SIDEBAR ===
    function toggleSidebar(){
      const sb=document.getElementById('sidebar'),ov=document.getElementById('sidebar-overlay');
      if(sb.classList.contains('open'))closeSidebar();
      else{sb.classList.add('open');ov.classList.add('open');}
    }
    function closeSidebar(){
      document.getElementById('sidebar').classList.remove('open');
      document.getElementById('sidebar-overlay').classList.remove('open');
    }

    // === TOAST ===
    function showToast(msg,type){
      const tc=document.getElementById('toast-container');
      const t=document.createElement('div');t.className='toast '+(type||'');t.textContent=msg;
      tc.appendChild(t);
      setTimeout(()=>{t.style.animation='toastOut 0.3s forwards';setTimeout(()=>t.remove(),300);},4000);
    }

    // === HELPERS ===
    function esc(s){const d=document.createElement('div');d.textContent=s;return d.innerHTML;}
    </script>
    </body>
    </html>
    """
}
