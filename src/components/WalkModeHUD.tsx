"use client";

interface WalkModeHUDProps {
    visible: boolean;
    onExit?: () => void;
}

export default function WalkModeHUD({ visible, onExit }: WalkModeHUDProps) {
    if (!visible) return null;

    return (
        <>
            {/* Crosshair */}
            <div
                style={{
                    position: "fixed",
                    top: "50%",
                    left: "50%",
                    transform: "translate(-50%, -50%)",
                    pointerEvents: "none",
                    zIndex: 1000,
                }}
            >
                {/* Horizontal line */}
                <div
                    style={{
                        position: "absolute",
                        top: "50%",
                        left: "50%",
                        transform: "translate(-50%, -50%)",
                        width: 24,
                        height: 2,
                        backgroundColor: "rgba(255, 255, 255, 0.75)",
                        borderRadius: 1,
                        boxShadow: "0 0 6px rgba(0,0,0,0.6)",
                    }}
                />
                {/* Vertical line */}
                <div
                    style={{
                        position: "absolute",
                        top: "50%",
                        left: "50%",
                        transform: "translate(-50%, -50%)",
                        width: 2,
                        height: 24,
                        backgroundColor: "rgba(255, 255, 255, 0.75)",
                        borderRadius: 1,
                        boxShadow: "0 0 6px rgba(0,0,0,0.6)",
                    }}
                />
                {/* Center dot */}
                <div
                    style={{
                        position: "absolute",
                        top: "50%",
                        left: "50%",
                        transform: "translate(-50%, -50%)",
                        width: 4,
                        height: 4,
                        backgroundColor: "white",
                        borderRadius: "50%",
                        boxShadow: "0 0 8px rgba(200, 230, 74, 0.7)",
                    }}
                />
            </div>

            {/* Exit button (top right) */}
            {onExit && (
                <button
                    onClick={onExit}
                    style={{
                        position: "fixed",
                        top: 16,
                        right: 16,
                        zIndex: 1001,
                        padding: "8px 16px",
                        background: "rgba(10, 10, 20, 0.75)",
                        backdropFilter: "blur(8px)",
                        border: "1px solid rgba(255, 255, 255, 0.15)",
                        borderRadius: 8,
                        color: "rgba(255, 255, 255, 0.7)",
                        fontSize: 13,
                        fontFamily: "monospace",
                        cursor: "pointer",
                        transition: "all 0.2s",
                    }}
                    onMouseEnter={(e) => {
                        e.currentTarget.style.background = "rgba(255, 60, 60, 0.4)";
                        e.currentTarget.style.color = "white";
                    }}
                    onMouseLeave={(e) => {
                        e.currentTarget.style.background = "rgba(10, 10, 20, 0.75)";
                        e.currentTarget.style.color = "rgba(255, 255, 255, 0.7)";
                    }}
                >
                    ✕ Exit Walk
                </button>
            )}

            {/* Controls hint bar (bottom center) */}
            <div
                style={{
                    position: "fixed",
                    bottom: 24,
                    left: "50%",
                    transform: "translateX(-50%)",
                    display: "flex",
                    gap: 16,
                    alignItems: "center",
                    padding: "10px 24px",
                    background: "rgba(10, 10, 20, 0.7)",
                    backdropFilter: "blur(8px)",
                    borderRadius: 10,
                    border: "1px solid rgba(255, 255, 255, 0.1)",
                    color: "rgba(255, 255, 255, 0.65)",
                    fontSize: 13,
                    fontFamily: "monospace",
                    pointerEvents: "none",
                    zIndex: 1000,
                }}
            >
                <span><kbd style={kbdStyle}>W</kbd><kbd style={kbdStyle}>A</kbd><kbd style={kbdStyle}>S</kbd><kbd style={kbdStyle}>D</kbd> Move</span>
                <span style={{ opacity: 0.3 }}>·</span>
                <span><kbd style={kbdStyle}>Shift</kbd> Sprint</span>
                <span style={{ opacity: 0.3 }}>·</span>
                <span><kbd style={kbdStyle}>Space</kbd> Jump</span>
                <span style={{ opacity: 0.3 }}>·</span>
                <span><kbd style={kbdStyle}>ESC</kbd> Exit</span>
            </div>

            {/* Click to look hint (appears below crosshair) */}
            <div
                style={{
                    position: "fixed",
                    top: "50%",
                    left: "50%",
                    transform: "translate(-50%, calc(-50% + 44px))",
                    color: "rgba(255, 255, 255, 0.45)",
                    fontSize: 14,
                    fontFamily: "monospace",
                    pointerEvents: "none",
                    zIndex: 1000,
                    textAlign: "center",
                    animation: "walkHintPulse 2.5s ease-in-out infinite",
                }}
            >
                Click to look around
            </div>

            <style>{`
                @keyframes walkHintPulse {
                    0%, 100% { opacity: 0.4; }
                    50% { opacity: 0.85; }
                }
            `}</style>
        </>
    );
}

const kbdStyle: React.CSSProperties = {
    display: "inline-block",
    padding: "2px 7px",
    marginRight: 3,
    background: "rgba(255, 255, 255, 0.1)",
    borderRadius: 4,
    border: "1px solid rgba(255, 255, 255, 0.15)",
    fontSize: 11,
    fontWeight: 700,
    lineHeight: "16px",
    verticalAlign: "middle",
};
