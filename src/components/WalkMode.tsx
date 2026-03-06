"use client";

import { useRef, useEffect, useCallback } from "react";
import { useFrame, useThree } from "@react-three/fiber";
import * as THREE from "three";
import type { CityBuilding } from "@/lib/github";

// ─── Constants ─────────────────────────────────────────────────

const EYE_HEIGHT = 8;        // Camera height (human scale relative to buildings)
const WALK_SPEED = 40;       // Units per second
const SPRINT_SPEED = 72;     // Units per second (Shift held)
const JUMP_VELOCITY = 30;    // Initial upward velocity
const GRAVITY = -80;         // Downward acceleration
const MOUSE_SENSITIVITY = 0.002;
const MAX_PITCH = Math.PI * 0.47; // ~85 degrees up/down
const COLLISION_RADIUS = 3;  // Player collision cylinder radius
const COLLISION_MARGIN = 1;  // Extra margin on building edges
const BOUNDARY_MARGIN = 50;  // Extra padding beyond city radius
const BASE_FOV = 75;         // Normal FOV
const SPRINT_FOV = 85;       // Widened FOV while sprinting
const HEAD_BOB_SPEED = 12;   // Head bob frequency
const HEAD_BOB_AMOUNT = 0.25; // Head bob amplitude

// Spatial grid cell size for collision lookups
const GRID_CELL = 100;

// Transition duration (seconds) when entering/exiting walk mode
const TRANSITION_DURATION = 0.8;

// ─── Pre-allocated temp vectors (avoid GC in useFrame) ─────────

const _forward = new THREE.Vector3();
const _right = new THREE.Vector3();
const _moveDir = new THREE.Vector3();
const _newPos = new THREE.Vector3();

// ─── Spatial Grid for Collision ────────────────────────────────

interface CollisionGrid {
    cells: Map<string, number[]>;
}

function buildCollisionGrid(buildings: CityBuilding[]): CollisionGrid {
    const cells = new Map<string, number[]>();
    for (let i = 0; i < buildings.length; i++) {
        const b = buildings[i];
        // A building can span multiple cells — insert into all cells it touches
        const halfW = b.width / 2 + COLLISION_MARGIN;
        const halfD = b.depth / 2 + COLLISION_MARGIN;
        const minCx = Math.floor((b.position[0] - halfW) / GRID_CELL);
        const maxCx = Math.floor((b.position[0] + halfW) / GRID_CELL);
        const minCz = Math.floor((b.position[2] - halfD) / GRID_CELL);
        const maxCz = Math.floor((b.position[2] + halfD) / GRID_CELL);
        for (let cx = minCx; cx <= maxCx; cx++) {
            for (let cz = minCz; cz <= maxCz; cz++) {
                const key = `${cx},${cz}`;
                let arr = cells.get(key);
                if (!arr) { arr = []; cells.set(key, arr); }
                arr.push(i);
            }
        }
    }
    return { cells };
}

function queryNearbyBuildings(grid: CollisionGrid, x: number, z: number): number[] {
    const result: number[] = [];
    const cx = Math.floor(x / GRID_CELL);
    const cz = Math.floor(z / GRID_CELL);
    // Check 3x3 neighborhood
    for (let dx = -1; dx <= 1; dx++) {
        for (let dz = -1; dz <= 1; dz++) {
            const arr = grid.cells.get(`${cx + dx},${cz + dz}`);
            if (arr) {
                for (let i = 0; i < arr.length; i++) result.push(arr[i]);
            }
        }
    }
    return result;
}

// ─── AABB Collision Check ──────────────────────────────────────

function checkCollision(
    x: number, z: number,
    buildings: CityBuilding[],
    grid: CollisionGrid,
): { blocked: boolean; slideX: number; slideZ: number } {
    const nearby = queryNearbyBuildings(grid, x, z);
    let blocked = false;
    let slideX = x;
    let slideZ = z;

    for (let i = 0; i < nearby.length; i++) {
        const b = buildings[nearby[i]];
        const bx = b.position[0];
        const bz = b.position[2];
        const halfW = b.width / 2 + COLLISION_MARGIN;
        const halfD = b.depth / 2 + COLLISION_MARGIN;

        // Check AABB overlap with player cylinder
        const closestX = Math.max(bx - halfW, Math.min(x, bx + halfW));
        const closestZ = Math.max(bz - halfD, Math.min(z, bz + halfD));
        const dx = x - closestX;
        const dz = z - closestZ;
        const distSq = dx * dx + dz * dz;

        if (distSq < COLLISION_RADIUS * COLLISION_RADIUS) {
            blocked = true;
            // Push player out — slide along the wall
            const dist = Math.sqrt(distSq);
            if (dist > 0.001) {
                const pushDist = COLLISION_RADIUS - dist;
                slideX += (dx / dist) * pushDist;
                slideZ += (dz / dist) * pushDist;
            } else {
                // Player is exactly at the closest point — push away from center
                const toCenterX = x - bx;
                const toCenterZ = z - bz;
                const toCenterLen = Math.sqrt(toCenterX * toCenterX + toCenterZ * toCenterZ);
                if (toCenterLen > 0.001) {
                    slideX += (toCenterX / toCenterLen) * COLLISION_RADIUS;
                    slideZ += (toCenterZ / toCenterLen) * COLLISION_RADIUS;
                }
            }
        }
    }

    return { blocked, slideX, slideZ };
}

// ─── Raycast for building under crosshair ──────────────────────

function raycastBuilding(
    camera: THREE.Camera,
    buildings: CityBuilding[],
    grid: CollisionGrid,
): CityBuilding | null {
    // Cast a ray from camera center forward
    const dir = new THREE.Vector3(0, 0, -1).applyQuaternion(camera.quaternion);
    const origin = camera.position.clone();

    let closestDist = 100; // Max interaction distance
    let closest: CityBuilding | null = null;

    // Check buildings near the camera
    const nearby = queryNearbyBuildings(grid, origin.x, origin.z);

    for (let i = 0; i < nearby.length; i++) {
        const b = buildings[nearby[i]];
        const halfW = b.width / 2;
        const halfD = b.depth / 2;

        // Simple ray-AABB intersection
        const minX = b.position[0] - halfW;
        const maxX = b.position[0] + halfW;
        const minY = 0;
        const maxY = b.height;
        const minZ = b.position[2] - halfD;
        const maxZ = b.position[2] + halfD;

        let tmin = (minX - origin.x) / (dir.x || 0.0001);
        let tmax = (maxX - origin.x) / (dir.x || 0.0001);
        if (tmin > tmax) { const tmp = tmin; tmin = tmax; tmax = tmp; }

        let tymin = (minY - origin.y) / (dir.y || 0.0001);
        let tymax = (maxY - origin.y) / (dir.y || 0.0001);
        if (tymin > tymax) { const tmp = tymin; tymin = tymax; tymax = tmp; }

        if (tmin > tymax || tymin > tmax) continue;
        tmin = Math.max(tmin, tymin);
        tmax = Math.min(tmax, tymax);

        let tzmin = (minZ - origin.z) / (dir.z || 0.0001);
        let tzmax = (maxZ - origin.z) / (dir.z || 0.0001);
        if (tzmin > tzmax) { const tmp = tzmin; tzmin = tzmax; tzmax = tmp; }

        if (tmin > tzmax || tzmin > tmax) continue;
        tmin = Math.max(tmin, tzmin);

        if (tmin > 0 && tmin < closestDist) {
            closestDist = tmin;
            closest = b;
        }
    }

    return closest;
}

// ─── Component ─────────────────────────────────────────────────

interface WalkModeProps {
    buildings: CityBuilding[];
    cityRadius: number;
    onExit: () => void;
    onBuildingClick?: (building: CityBuilding) => void;
}

export default function WalkMode({ buildings, cityRadius, onExit, onBuildingClick }: WalkModeProps) {
    const { camera, gl } = useThree();

    // Player state
    const playerPos = useRef(new THREE.Vector3(50, EYE_HEIGHT, 50));
    const yaw = useRef(0);       // Horizontal rotation (radians)
    const pitch = useRef(0);     // Vertical rotation (radians)
    const velocityY = useRef(0); // Vertical velocity (for jumping)
    const isGrounded = useRef(true);
    const keys = useRef<Record<string, boolean>>({});
    const headBobPhase = useRef(0);  // For head bob animation
    const currentFov = useRef(BASE_FOV);
    const walkDistance = useRef(0); // Tracks distance walked for head bob

    // Pointer lock state
    const isLocked = useRef(false);

    // Transition state
    const transitioning = useRef(true);
    const transitionStart = useRef(0);
    const transitionFromPos = useRef(new THREE.Vector3());
    const transitionFromQuat = useRef(new THREE.Quaternion());
    const savedFov = useRef(BASE_FOV);

    // Collision grid (built once)
    const collisionGrid = useRef<CollisionGrid | null>(null);
    if (!collisionGrid.current) {
        collisionGrid.current = buildCollisionGrid(buildings);
    }

    // Store exit callback in ref so event listeners always see latest
    const onExitRef = useRef(onExit);
    onExitRef.current = onExit;
    const onBuildingClickRef = useRef(onBuildingClick);
    onBuildingClickRef.current = onBuildingClick;

    // ── Initialize: capture starting camera position for transition ──
    useEffect(() => {
        transitionFromPos.current.copy(camera.position);
        transitionFromQuat.current.copy(camera.quaternion);
        transitionStart.current = -1; // Will be set on first frame
        transitioning.current = true;

        // Save current FOV to restore on exit
        if ((camera as THREE.PerspectiveCamera).fov) {
            savedFov.current = (camera as THREE.PerspectiveCamera).fov;
        }

        // Find a good starting position: near center, not inside a building
        const startPos = new THREE.Vector3(50, EYE_HEIGHT, 50);
        if (collisionGrid.current) {
            const result = checkCollision(startPos.x, startPos.z, buildings, collisionGrid.current);
            if (result.blocked) {
                startPos.x = result.slideX;
                startPos.z = result.slideZ;
            }
        }
        playerPos.current.copy(startPos);
        yaw.current = Math.atan2(startPos.x, startPos.z);
        // eslint-disable-next-line react-hooks/exhaustive-deps
    }, []);

    // ── Keyboard handlers ──
    useEffect(() => {
        const onKeyDown = (e: KeyboardEvent) => {
            keys.current[e.code] = true;
            if (e.code === "Escape") {
                if (isLocked.current) {
                    // First ESC: just release pointer lock
                    document.exitPointerLock?.();
                } else {
                    // Second ESC (pointer already unlocked): exit walk mode
                    // Restore original FOV
                    if ((camera as THREE.PerspectiveCamera).fov) {
                        (camera as THREE.PerspectiveCamera).fov = savedFov.current;
                        (camera as THREE.PerspectiveCamera).updateProjectionMatrix();
                    }
                    onExitRef.current();
                }
            }
        };
        const onKeyUp = (e: KeyboardEvent) => {
            keys.current[e.code] = false;
        };

        window.addEventListener("keydown", onKeyDown);
        window.addEventListener("keyup", onKeyUp);
        return () => {
            window.removeEventListener("keydown", onKeyDown);
            window.removeEventListener("keyup", onKeyUp);
        };
    }, [camera]);

    // ── Pointer Lock ──
    const requestLock = useCallback(() => {
        gl.domElement.requestPointerLock?.();
    }, [gl]);

    useEffect(() => {
        const canvas = gl.domElement;

        const onLockChange = () => {
            isLocked.current = document.pointerLockElement === canvas;
        };

        const onMouseMove = (e: MouseEvent) => {
            if (!isLocked.current) return;
            yaw.current -= e.movementX * MOUSE_SENSITIVITY;
            pitch.current -= e.movementY * MOUSE_SENSITIVITY;
            pitch.current = Math.max(-MAX_PITCH, Math.min(MAX_PITCH, pitch.current));
        };

        const onClick = (e: MouseEvent) => {
            if (!isLocked.current) {
                // Click to lock pointer
                requestLock();
                return;
            }
            // Raycast to building under crosshair
            if (collisionGrid.current && onBuildingClickRef.current) {
                const hit = raycastBuilding(camera, buildings, collisionGrid.current);
                if (hit) {
                    onBuildingClickRef.current(hit);
                }
            }
        };

        document.addEventListener("pointerlockchange", onLockChange);
        canvas.addEventListener("mousemove", onMouseMove);
        canvas.addEventListener("click", onClick);

        return () => {
            document.removeEventListener("pointerlockchange", onLockChange);
            canvas.removeEventListener("mousemove", onMouseMove);
            canvas.removeEventListener("click", onClick);
            // Release pointer lock on unmount
            if (document.pointerLockElement === canvas) {
                document.exitPointerLock?.();
            }
        };
    }, [gl, camera, buildings, requestLock]);

    // ── Cleanup: restore FOV on unmount ──
    useEffect(() => {
        return () => {
            if ((camera as THREE.PerspectiveCamera).fov) {
                (camera as THREE.PerspectiveCamera).fov = savedFov.current;
                (camera as THREE.PerspectiveCamera).updateProjectionMatrix();
            }
        };
    }, [camera]);

    // ── Main update loop ──
    useFrame(({ clock }, delta) => {
        const dt = Math.min(delta, 0.05); // Cap dt to prevent tunneling
        const now = clock.elapsedTime;
        const grid = collisionGrid.current!;

        // ── Transition animation ──
        if (transitioning.current) {
            if (transitionStart.current < 0) transitionStart.current = now;
            const elapsed = now - transitionStart.current;
            const progress = Math.min(1, elapsed / TRANSITION_DURATION);
            // Smootherstep for nicer easing
            const t = progress * progress * progress * (progress * (progress * 6 - 15) + 10);

            const targetPos = playerPos.current;
            camera.position.lerpVectors(transitionFromPos.current, targetPos, t);

            // Compute target quaternion from yaw/pitch
            const euler = new THREE.Euler(pitch.current, yaw.current, 0, "YXZ");
            const targetQuat = new THREE.Quaternion().setFromEuler(euler);
            camera.quaternion.slerpQuaternions(transitionFromQuat.current, targetQuat, t);

            if (progress >= 1) {
                transitioning.current = false;
            }
            return; // Don't process input during transition
        }

        // ── Movement ──
        const k = keys.current;
        const isSprint = k["ShiftLeft"] || k["ShiftRight"];
        const speed = isSprint ? SPRINT_SPEED : WALK_SPEED;

        // Forward direction (on XZ plane) — camera faces (-sin(yaw), 0, -cos(yaw)) with YXZ Euler
        _forward.set(-Math.sin(yaw.current), 0, -Math.cos(yaw.current));
        _right.set(-_forward.z, 0, _forward.x);

        // Accumulate movement
        _moveDir.set(0, 0, 0);
        if (k["KeyW"] || k["ArrowUp"]) _moveDir.add(_forward);
        if (k["KeyS"] || k["ArrowDown"]) _moveDir.sub(_forward);
        if (k["KeyA"] || k["ArrowLeft"]) _moveDir.sub(_right);
        if (k["KeyD"] || k["ArrowRight"]) _moveDir.add(_right);

        const isMoving = _moveDir.lengthSq() > 0;
        if (isMoving) {
            _moveDir.normalize().multiplyScalar(speed * dt);
        }

        // ── Jump / Gravity ──
        if ((k["Space"]) && isGrounded.current) {
            velocityY.current = JUMP_VELOCITY;
            isGrounded.current = false;
        }

        velocityY.current += GRAVITY * dt;
        const newY = playerPos.current.y + velocityY.current * dt;

        if (newY <= EYE_HEIGHT) {
            playerPos.current.y = EYE_HEIGHT;
            velocityY.current = 0;
            isGrounded.current = true;
        } else {
            playerPos.current.y = newY;
        }

        // ── Apply horizontal movement with collision ──
        _newPos.set(
            playerPos.current.x + _moveDir.x,
            playerPos.current.y,
            playerPos.current.z + _moveDir.z,
        );

        // Collision check
        const collision = checkCollision(_newPos.x, _newPos.z, buildings, grid);
        if (collision.blocked) {
            _newPos.x = collision.slideX;
            _newPos.z = collision.slideZ;
        }

        // Clamp to city bounds
        const maxDist = cityRadius + BOUNDARY_MARGIN;
        const distFromCenter = Math.sqrt(_newPos.x * _newPos.x + _newPos.z * _newPos.z);
        if (distFromCenter > maxDist) {
            _newPos.x *= maxDist / distFromCenter;
            _newPos.z *= maxDist / distFromCenter;
        }

        playerPos.current.x = _newPos.x;
        playerPos.current.z = _newPos.z;

        // ── Head bob ──
        let headBobOffset = 0;
        if (isMoving && isGrounded.current) {
            walkDistance.current += speed * dt;
            headBobPhase.current = walkDistance.current * HEAD_BOB_SPEED * 0.1;
            headBobOffset = Math.sin(headBobPhase.current) * HEAD_BOB_AMOUNT;
        }

        // ── Sprint FOV ──
        const targetFov = isSprint && isMoving ? SPRINT_FOV : BASE_FOV;
        currentFov.current += (targetFov - currentFov.current) * Math.min(1, dt * 8);
        const perspCam = camera as THREE.PerspectiveCamera;
        if (perspCam.fov !== undefined) {
            perspCam.fov = currentFov.current;
            perspCam.updateProjectionMatrix();
        }

        // ── Update camera ──
        camera.position.set(
            playerPos.current.x,
            playerPos.current.y + headBobOffset,
            playerPos.current.z
        );
        const euler = new THREE.Euler(pitch.current, yaw.current, 0, "YXZ");
        camera.quaternion.setFromEuler(euler);

        // Update cursor style
        document.body.style.cursor = isLocked.current ? "none" : "pointer";
    });

    // Cleanup cursor on unmount
    useEffect(() => {
        return () => {
            document.body.style.cursor = "auto";
        };
    }, []);

    // This component has no visible 3D elements — it only controls the camera
    return null;
}
