// Kill any process on port 8000, then exit cleanly
const { execSync } = require('child_process');
try {
    const out = execSync('netstat -ano | findstr :8000 | findstr LISTENING', { encoding: 'utf8' });
    const lines = out.trim().split('\n');
    const pids = new Set();
    for (const line of lines) {
        const parts = line.trim().split(/\s+/);
        const pid = parts[parts.length - 1];
        if (pid && pid !== '0') pids.add(pid);
    }
    for (const pid of pids) {
        try { execSync(`taskkill /PID ${pid} /F`, { encoding: 'utf8' }); } catch { }
    }
    if (pids.size) console.log(`Killed ${pids.size} process(es) on port 8000`);
} catch {
    // Nothing on port 8000, all good
}
