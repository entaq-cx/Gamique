//! Hand-curated, zero-`@cImport` C-ABI bindings for Box2D v3.2.0.
//!
//! Every struct layout, padding byte, enum ordinal, and function signature
//! is verified directly against `<box2d/box2d.h>` via `abi_parity_test.zig`.

const std = @import("std");

pub const MAX_POLYGON_VERTICES: usize = 8;

pub const WorldId = extern struct {
    index1: u16 = 0,
    generation: u16 = 0,
};

pub const BodyId = extern struct {
    index1: i32 = 0,
    world0: u16 = 0,
    generation: u16 = 0,
};

pub const ShapeId = extern struct {
    index1: i32 = 0,
    world0: u16 = 0,
    generation: u16 = 0,
};

pub const ChainId = extern struct {
    index1: i32 = 0,
    world0: u16 = 0,
    generation: u16 = 0,
};

pub const JointId = extern struct {
    index1: i32 = 0,
    world0: u16 = 0,
    generation: u16 = 0,
};

pub const ContactId = extern struct {
    index1: i32 = 0,
    world0: u16 = 0,
    padding: i16 = 0,
    generation: u32 = 0,
};

pub const Vec2 = extern struct {
    x: f32 = 0.0,
    y: f32 = 0.0,
};

pub const Rot = extern struct {
    c: f32 = 1.0,
    s: f32 = 0.0,
};

pub const Transform = extern struct {
    p: Vec2 = .{},
    q: Rot = .{},
};

pub const AABB = extern struct {
    lowerBound: Vec2 = .{},
    upperBound: Vec2 = .{},
};

pub const TaskCallbackFcn = *const fn (taskContext: ?*anyopaque) callconv(.c) void;
pub const EnqueueTaskCallbackFcn = *const fn (
    task: TaskCallbackFcn,
    taskContext: ?*anyopaque,
    userContext: ?*anyopaque,
) callconv(.c) ?*anyopaque;
pub const FinishTaskCallbackFcn = *const fn (userTask: ?*anyopaque, userContext: ?*anyopaque) callconv(.c) void;
pub const FrictionCallbackFcn = *const fn (f32, u64, f32, u64) callconv(.c) f32;
pub const RestitutionCallbackFcn = *const fn (f32, u64, f32, u64) callconv(.c) f32;

pub const OverlapResultCallbackFcn = *const fn (shapeId: ShapeId, context: ?*anyopaque) callconv(.c) bool;
pub const CastResultCallbackFcn = *const fn (
    shapeId: ShapeId,
    point: Vec2,
    normal: Vec2,
    fraction: f32,
    context: ?*anyopaque,
) callconv(.c) f32;

pub const TreeStats = extern struct {
    nodeVisits: c_int = 0,
    leafVisits: c_int = 0,
};

pub const RayResult = extern struct {
    shapeId: ShapeId = .{},
    point: Vec2 = .{},
    normal: Vec2 = .{},
    fraction: f32 = 0.0,
    nodeVisits: c_int = 0,
    leafVisits: c_int = 0,
    hit: bool = false,
};

pub const Capacity = extern struct {
    staticShapeCount: c_int = 0,
    dynamicShapeCount: c_int = 0,
    staticBodyCount: c_int = 0,
    dynamicBodyCount: c_int = 0,
    contactCount: c_int = 0,
    arenaByteCount: c_int = 0,
};

pub const WorldDef = extern struct {
    gravity: Vec2,
    restitutionThreshold: f32,
    restitutionIterations: c_int,
    enableRestitutionPropagation: bool,
    hitEventThreshold: f32,
    contactHertz: f32,
    contactDampingRatio: f32,
    contactSpeed: f32,
    maximumLinearSpeed: f32,
    frictionCallback: ?FrictionCallbackFcn,
    restitutionCallback: ?RestitutionCallbackFcn,
    enableSleep: bool,
    enableContinuous: bool,
    workerCount: c_int,
    enqueueTask: ?EnqueueTaskCallbackFcn,
    finishTask: ?FinishTaskCallbackFcn,
    userTaskContext: ?*anyopaque,
    userData: ?*anyopaque,
    capacity: Capacity,
    internalValue: c_int,
};

pub const BodyType = enum(c_int) {
    static = 0,
    kinematic = 1,
    dynamic = 2,
    count = 3,
};

pub const MotionLocks = extern struct {
    linearX: bool = false,
    linearY: bool = false,
    angularZ: bool = false,
};

pub const BodyDef = extern struct {
    type: BodyType,
    position: Vec2,
    rotation: Rot,
    linearVelocity: Vec2,
    angularVelocity: f32,
    linearDamping: f32,
    angularDamping: f32,
    gravityScale: f32,
    sleepThreshold: f32,
    safetyFactor: f32,
    name: ?[*:0]const u8,
    userData: ?*anyopaque,
    motionLocks: MotionLocks,
    enableSleep: bool,
    isAwake: bool,
    isBullet: bool,
    isEnabled: bool,
    allowFastRotation: bool,
    enableContactRecycling: bool,
    internalValue: c_int,
};

pub const Filter = extern struct {
    categoryBits: u64,
    maskBits: u64,
    groupIndex: c_int,
};

pub const QueryFilter = extern struct {
    categoryBits: u64,
    maskBits: u64,
};

pub const ShapeType = enum(c_int) {
    circle = 0,
    capsule = 1,
    segment = 2,
    polygon = 3,
    chain_segment = 4,
    count = 5,
};

pub const SurfaceMaterial = extern struct {
    friction: f32,
    restitution: f32,
    rollingResistance: f32,
    tangentSpeed: f32,
    userMaterialId: u64,
    customColor: u32,
};

pub const ShapeDef = extern struct {
    userData: ?*anyopaque,
    material: SurfaceMaterial,
    density: f32,
    filter: Filter,
    enableCustomFiltering: bool,
    isSensor: bool,
    enableSensorEvents: bool,
    enableContactEvents: bool,
    enableHitEvents: bool,
    enablePreSolveEvents: bool,
    invokeContactCreation: bool,
    updateBodyMass: bool,
    internalValue: c_int,
};

pub const Circle = extern struct {
    center: Vec2 = .{},
    radius: f32 = 0.5,
};

pub const Capsule = extern struct {
    center1: Vec2 = .{},
    center2: Vec2 = .{},
    radius: f32 = 0.25,
};

pub const Segment = extern struct {
    point1: Vec2 = .{},
    point2: Vec2 = .{},
};

pub const Polygon = extern struct {
    vertices: [MAX_POLYGON_VERTICES]Vec2 = @splat(.{}),
    normals: [MAX_POLYGON_VERTICES]Vec2 = @splat(.{}),
    centroid: Vec2 = .{},
    radius: f32 = 0.0,
    count: c_int = 0,
};

pub const Hull = extern struct {
    points: [MAX_POLYGON_VERTICES]Vec2 = @splat(.{}),
    count: c_int = 0,
};

pub const JointType = enum(c_int) {
    distance = 0,
    filter = 1,
    motor = 2,
    mover = 3,
    pogo = 4,
    prismatic = 5,
    revolute = 6,
    weld = 7,
    wheel = 8,
};

pub const JointDef = extern struct {
    userData: ?*anyopaque,
    bodyIdA: BodyId,
    bodyIdB: BodyId,
    localFrameA: Transform,
    localFrameB: Transform,
    forceThreshold: f32,
    torqueThreshold: f32,
    constraintHertz: f32,
    constraintDampingRatio: f32,
    drawScale: f32,
    collideConnected: bool,
};

pub const DistanceJointDef = extern struct {
    base: JointDef,
    length: f32,
    enableSpring: bool,
    lowerSpringForce: f32,
    upperSpringForce: f32,
    hertz: f32,
    dampingRatio: f32,
    enableLimit: bool,
    minLength: f32,
    maxLength: f32,
    enableMotor: bool,
    maxMotorForce: f32,
    motorSpeed: f32,
    internalValue: c_int,
};

pub const PrismaticJointDef = extern struct {
    base: JointDef,
    enableSpring: bool,
    hertz: f32,
    dampingRatio: f32,
    targetTranslation: f32,
    enableLimit: bool,
    lowerTranslation: f32,
    upperTranslation: f32,
    enableMotor: bool,
    maxMotorForce: f32,
    motorSpeed: f32,
    internalValue: c_int,
};

pub const RevoluteJointDef = extern struct {
    base: JointDef,
    targetAngle: f32,
    enableSpring: bool,
    hertz: f32,
    dampingRatio: f32,
    enableLimit: bool,
    lowerAngle: f32,
    upperAngle: f32,
    enableMotor: bool,
    maxMotorTorque: f32,
    motorSpeed: f32,
    internalValue: c_int,
};

pub const WeldJointDef = extern struct {
    base: JointDef,
    linearHertz: f32,
    angularHertz: f32,
    linearDampingRatio: f32,
    angularDampingRatio: f32,
    internalValue: c_int,
};

pub const SensorBeginTouchEvent = extern struct {
    sensorShapeId: ShapeId,
    visitorShapeId: ShapeId,
};

pub const SensorEndTouchEvent = extern struct {
    sensorShapeId: ShapeId,
    visitorShapeId: ShapeId,
};

pub const SensorEvents = extern struct {
    beginEvents: ?[*]SensorBeginTouchEvent,
    endEvents: ?[*]SensorEndTouchEvent,
    beginCount: c_int,
    endCount: c_int,
};

pub const ContactBeginTouchEvent = extern struct {
    shapeIdA: ShapeId,
    shapeIdB: ShapeId,
    contactId: ContactId,
};

pub const ContactEndTouchEvent = extern struct {
    shapeIdA: ShapeId,
    shapeIdB: ShapeId,
    contactId: ContactId,
};

pub const ContactHitEvent = extern struct {
    shapeIdA: ShapeId,
    shapeIdB: ShapeId,
    contactId: ContactId,
    point: Vec2,
    normal: Vec2,
    approachSpeed: f32,
};

pub const ContactEvents = extern struct {
    beginEvents: ?[*]ContactBeginTouchEvent,
    endEvents: ?[*]ContactEndTouchEvent,
    hitEvents: ?[*]ContactHitEvent,
    beginCount: c_int,
    endCount: c_int,
    hitCount: c_int,
};

// ---------------------------------------------------------------------------
// Extern Box2D v3.2.0 API functions
// ---------------------------------------------------------------------------

pub extern "c" fn b2DefaultWorldDef() WorldDef;
pub extern "c" fn b2DefaultBodyDef() BodyDef;
pub extern "c" fn b2DefaultFilter() Filter;
pub extern "c" fn b2DefaultQueryFilter() QueryFilter;
pub extern "c" fn b2DefaultSurfaceMaterial() SurfaceMaterial;
pub extern "c" fn b2DefaultShapeDef() ShapeDef;
pub extern "c" fn b2DefaultDistanceJointDef() DistanceJointDef;
pub extern "c" fn b2DefaultPrismaticJointDef() PrismaticJointDef;
pub extern "c" fn b2DefaultRevoluteJointDef() RevoluteJointDef;
pub extern "c" fn b2DefaultWeldJointDef() WeldJointDef;

pub extern "c" fn b2CreateWorld(def: *const WorldDef) WorldId;
pub extern "c" fn b2DestroyWorld(worldId: WorldId) void;
pub extern "c" fn b2World_IsValid(id: WorldId) bool;
pub extern "c" fn b2World_Step(worldId: WorldId, timeStep: f32, subStepCount: c_int) void;
pub extern "c" fn b2World_SetGravity(worldId: WorldId, gravity: Vec2) void;
pub extern "c" fn b2World_GetGravity(worldId: WorldId) Vec2;
pub extern "c" fn b2World_GetAwakeBodyCount(worldId: WorldId) c_int;
pub extern "c" fn b2World_CastRayClosest(worldId: WorldId, origin: Vec2, translation: Vec2, filter: QueryFilter) RayResult;
pub extern "c" fn b2World_CastRay(
    worldId: WorldId,
    origin: Vec2,
    translation: Vec2,
    filter: QueryFilter,
    fcn: CastResultCallbackFcn,
    context: ?*anyopaque,
) TreeStats;
pub extern "c" fn b2World_OverlapAABB(
    worldId: WorldId,
    origin: Vec2,
    aabb: AABB,
    filter: QueryFilter,
    fcn: OverlapResultCallbackFcn,
    context: ?*anyopaque,
) TreeStats;
pub extern "c" fn b2World_GetSensorEvents(worldId: WorldId) SensorEvents;
pub extern "c" fn b2World_GetContactEvents(worldId: WorldId) ContactEvents;

pub extern "c" fn b2CreateBody(worldId: WorldId, def: *const BodyDef) BodyId;
pub extern "c" fn b2DestroyBody(bodyId: BodyId) void;
pub extern "c" fn b2Body_IsValid(id: BodyId) bool;
pub extern "c" fn b2Body_GetPosition(bodyId: BodyId) Vec2;
pub extern "c" fn b2Body_GetRotation(bodyId: BodyId) Rot;
pub extern "c" fn b2Body_GetTransform(bodyId: BodyId) Transform;
pub extern "c" fn b2Body_SetTransform(bodyId: BodyId, position: Vec2, rotation: Rot) void;
pub extern "c" fn b2Body_GetLinearVelocity(bodyId: BodyId) Vec2;
pub extern "c" fn b2Body_GetAngularVelocity(bodyId: BodyId) f32;
pub extern "c" fn b2Body_SetLinearVelocity(bodyId: BodyId, linearVelocity: Vec2) void;
pub extern "c" fn b2Body_SetAngularVelocity(bodyId: BodyId, angularVelocity: f32) void;
pub extern "c" fn b2Body_ApplyForce(bodyId: BodyId, force: Vec2, point: Vec2, wake: bool) void;
pub extern "c" fn b2Body_ApplyForceToCenter(bodyId: BodyId, force: Vec2, wake: bool) void;
pub extern "c" fn b2Body_ApplyTorque(bodyId: BodyId, torque: f32, wake: bool) void;
pub extern "c" fn b2Body_ApplyLinearImpulse(bodyId: BodyId, impulse: Vec2, point: Vec2, wake: bool) void;
pub extern "c" fn b2Body_ApplyLinearImpulseToCenter(bodyId: BodyId, impulse: Vec2, wake: bool) void;
pub extern "c" fn b2Body_ApplyAngularImpulse(bodyId: BodyId, impulse: f32, wake: bool) void;
pub extern "c" fn b2Body_GetMass(bodyId: BodyId) f32;
pub extern "c" fn b2Body_SetUserData(bodyId: BodyId, userData: ?*anyopaque) void;
pub extern "c" fn b2Body_GetUserData(bodyId: BodyId) ?*anyopaque;
pub extern "c" fn b2Body_IsAwake(bodyId: BodyId) bool;
pub extern "c" fn b2Body_SetAwake(bodyId: BodyId, awake: bool) void;

pub extern "c" fn b2CreateCircleShape(bodyId: BodyId, def: *const ShapeDef, circle: *const Circle) ShapeId;
pub extern "c" fn b2CreateSegmentShape(bodyId: BodyId, def: *const ShapeDef, segment: *const Segment) ShapeId;
pub extern "c" fn b2CreateCapsuleShape(bodyId: BodyId, def: *const ShapeDef, capsule: *const Capsule) ShapeId;
pub extern "c" fn b2CreatePolygonShape(bodyId: BodyId, def: *const ShapeDef, polygon: *const Polygon) ShapeId;
pub extern "c" fn b2DestroyShape(shapeId: ShapeId, updateBodyMass: bool) void;
pub extern "c" fn b2Shape_IsValid(id: ShapeId) bool;
pub extern "c" fn b2Shape_GetBody(shapeId: ShapeId) BodyId;
pub extern "c" fn b2Shape_GetUserData(shapeId: ShapeId) ?*anyopaque;
pub extern "c" fn b2Shape_TestPoint(shapeId: ShapeId, point: Vec2) bool;

pub extern "c" fn b2MakeBox(halfWidth: f32, halfHeight: f32) Polygon;
pub extern "c" fn b2MakeOffsetBox(halfWidth: f32, halfHeight: f32, center: Vec2, rotation: Rot) Polygon;
pub extern "c" fn b2ComputeHull(points: [*]const Vec2, count: c_int) Hull;
pub extern "c" fn b2MakePolygon(hull: *const Hull, radius: f32) Polygon;

pub extern "c" fn b2CreateDistanceJoint(worldId: WorldId, def: *const DistanceJointDef) JointId;
pub extern "c" fn b2CreatePrismaticJoint(worldId: WorldId, def: *const PrismaticJointDef) JointId;
pub extern "c" fn b2CreateRevoluteJoint(worldId: WorldId, def: *const RevoluteJointDef) JointId;
pub extern "c" fn b2CreateWeldJoint(worldId: WorldId, def: *const WeldJointDef) JointId;
pub extern "c" fn b2DestroyJoint(jointId: JointId) void;
pub extern "c" fn b2Joint_IsValid(id: JointId) bool;
