// PLATO-GPU v2: Fixed Balance
// Key fixes: energy economy balanced, all strategies viable, 
// score = resources accumulated not time-alive

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <float.h>

#define MAX_ROOMS    128
#define MAX_AGENTS   256
#define MAX_ITEMS    2048
#define MAX_SCRIPTS  8
#define MAX_SLEN     32
#define BLK          128

// Actions
#define ACT_MOVE     0
#define ACT_GRAB     1
#define ACT_DROP     2
#define ACT_OBSERVE  3
#define ACT_TRADE    4
#define ACT_BUILD    5
#define ACT_GUARD    6
#define ACT_REST     7
#define ACT_SIGNAL   8

// Item types
#define ITEM_FOOD     0
#define ITEM_TOOL     1
#define ITEM_MATERIAL 2
#define ITEM_SCRIPT   3

// Room types
#define ROOM_HARBOR    0
#define ROOM_NAV       1
#define ROOM_ENGINE    2
#define ROOM_DECK      3
#define ROOM_WORKSHOP  4
#define ROOM_CARGO     5
#define ROOM_BRIDGE    6

typedef struct {
    int id, type;
    float x, y;
    int capacity, n_conn, connections[8];
    float energy_flow;
    int danger;
} Room;

typedef struct {
    int id, room_id, fleet, alive;
    float x, y, energy;
    int inventory[8];      // item IDs held (max 8)
    int n_inv;
    int score;             // = total items consumed + trades + builds
    int items_consumed;
    
    // Script
    int script[MAX_SCRIPTS][MAX_SLEN];
    int slen[MAX_SCRIPTS];
    int active_script, pc;
    
    // Traits (set at init, define behavior modifiers)
    int strategy;          // 0=explore 1=collect 2=build 3=trade 4=guard
    float aggression;
    float sociability;
} Agent;

typedef struct {
    int id, type, room_id, owner, active;
    float x, y;
    int value;
} Item;

typedef struct {
    Room rooms[MAX_ROOMS];
    Agent agents[MAX_AGENTS];
    Item items[MAX_ITEMS];
    int n_rooms, n_agents, n_items;
    int tick;
    int total_built, total_traded;
} Sim;

// Per-room territory grid for negative stigmergy
__device__ int terr[64][8][8]; // 64 rooms max, 8x8 grid per room

__device__ __host__ unsigned int rng(unsigned int *s) {
    *s = (*s * 1103515245 + 12345) & 0x7fffffff;
    return *s;
}
__device__ __host__ float rngf(unsigned int *s) { return (float)rng(s)/0x7fffffff; }

// ============================================================
// HOST INITIALIZATION
// ============================================================

void init_rooms(Sim *sim) {
    // Harbor — central hub
    Room *r = &sim->rooms[0];
    memset(r, 0, sizeof(Room));
    r->id=0; r->type=ROOM_HARBOR; r->x=50; r->y=50;
    r->capacity=50; r->n_conn=6;
    r->connections[0]=1; r->connections[1]=2; r->connections[2]=3;
    r->connections[3]=4; r->connections[4]=5; r->connections[5]=6;
    r->energy_flow=0; r->danger=0;
    
    // Other rooms — each connects back to harbor
    int types[] = {ROOM_NAV, ROOM_ENGINE, ROOM_DECK, ROOM_WORKSHOP, ROOM_CARGO, ROOM_BRIDGE};
    float positions[][2] = {{20,80},{80,80},{50,90},{80,20},{20,20},{50,10}};
    int caps[] = {30,20,40,15,10,5};
    float flows[] = {0.5f,2.0f,0.3f,1.5f,0.0f,3.0f};
    int dangers[] = {1,3,2,4,1,0};
    
    for(int i=0; i<6; i++) {
        Room *r = &sim->rooms[i+1];
        memset(r, 0, sizeof(Room));
        r->id=i+1; r->type=types[i];
        r->x=positions[i][0]; r->y=positions[i][1];
        r->capacity=caps[i]; r->n_conn=1;
        r->connections[0]=0; // connect to harbor
        r->energy_flow=flows[i]; r->danger=dangers[i];
    }
    sim->n_rooms = 7;
}

void init_agents(Sim *sim, int n, unsigned int seed) {
    for(int i=0; i<n; i++) {
        Agent *a = &sim->agents[i];
        memset(a, 0, sizeof(Agent));
        a->id = i;
        a->room_id = 0; // start in harbor
        a->fleet = (i < n/2) ? 0 : 1;
        a->x = rngf(&seed)*100;
        a->y = rngf(&seed)*100;
        a->energy = 200.0f; // start with more energy
        a->alive = 1;
        
        a->strategy = rng(&seed) % 5;
        a->aggression = rngf(&seed);
        a->sociability = rngf(&seed);
        
        // Generate script based on strategy
        int sl = 0;
        switch(a->strategy) {
            case 0: // explore: observe, move, observe, move, rest
                for(int j=0;j<MAX_SLEN;j++) a->script[0][j]=(j%3==2)?ACT_REST:((j%2)?ACT_MOVE:ACT_OBSERVE);
                sl = MAX_SLEN; break;
            case 1: // collect: observe, grab, rest, move
                { int seq[]={ACT_OBSERVE,ACT_GRAB,ACT_REST,ACT_MOVE};
                  for(int j=0;j<MAX_SLEN;j++) a->script[0][j]=seq[j%4]; sl=MAX_SLEN; } break;
            case 2: // build: observe, grab(material), build, rest, move
                { int seq[]={ACT_OBSERVE,ACT_GRAB,ACT_BUILD,ACT_REST,ACT_MOVE};
                  for(int j=0;j<MAX_SLEN;j++) a->script[0][j]=seq[j%5]; sl=MAX_SLEN; } break;
            case 3: // trade: observe, signal, trade, move
                { int seq[]={ACT_OBSERVE,ACT_SIGNAL,ACT_TRADE,ACT_MOVE};
                  for(int j=0;j<MAX_SLEN;j++) a->script[0][j]=seq[j%4]; sl=MAX_SLEN; } break;
            case 4: // guard: observe, guard, rest
                { int seq[]={ACT_OBSERVE,ACT_GUARD,ACT_REST};
                  for(int j=0;j<MAX_SLEN;j++) a->script[0][j]=seq[j%3]; sl=MAX_SLEN; } break;
        }
        a->slen[0] = sl;
        a->active_script = 0;
        a->pc = 0;
    }
    sim->n_agents = n;
}

void init_items(Sim *sim, int n, unsigned int seed) {
    for(int i=0; i<n && i<MAX_ITEMS; i++) {
        Item *it = &sim->items[i];
        it->id = i;
        it->type = rng(&seed) % 4; // food, tool, material, script
        it->room_id = rng(&seed) % sim->n_rooms;
        it->x = rngf(&seed)*100;
        it->y = rngf(&seed)*100;
        it->owner = -1;
        it->active = 1;
        it->value = (rng(&seed) % 5) + 1;
    }
    sim->n_items = n;
}

// ============================================================
// GPU SIMULATION KERNEL
// ============================================================

__device__ float rdist(float x1,float y1,float x2,float y2) {
    return sqrtf((x1-x2)*(x1-x2)+(y1-y2)*(y1-y2));
}

__global__ void sim_step(Sim *sim) {
    int i = blockIdx.x*blockDim.x+threadIdx.x;
    if(i >= sim->n_agents || !sim->agents[i].alive) return;
    
    Agent *a = &sim->agents[i];
    Room *room = &sim->rooms[a->room_id];
    unsigned int s = sim->tick*1000 + i*137;
    
    // Territory marking
    int gx = (int)(a->x/100.0f*8)%8;
    int gy = (int)(a->y/100.0f*8)%8;
    if(a->room_id < 64 && gx>=0 && gx<8 && gy>=0 && gy<8)
        atomicAdd(&terr[a->room_id][gy][gx], 1);
    
    // Execute script
    int action = ACT_REST;
    if(a->slen[a->active_script] > 0) {
        action = a->script[a->active_script][a->pc];
        a->pc = (a->pc+1) % a->slen[a->active_script];
    }
    
    // Perception
    int near_agents[16]; int na=0;
    int near_items[16]; int ni=0;
    for(int j=0; j<sim->n_agents && na<16; j++) {
        if(j==i || !sim->agents[j].alive || sim->agents[j].room_id!=a->room_id) continue;
        if(rdist(a->x,a->y,sim->agents[j].x,sim->agents[j].y)<25.0f)
            near_agents[na++] = j;
    }
    for(int j=0; j<sim->n_items && ni<16; j++) {
        if(!sim->items[j].active || sim->items[j].room_id!=a->room_id) continue;
        if(rdist(a->x,a->y,sim->items[j].x,sim->items[j].y)<20.0f)
            near_items[ni++] = j;
    }
    
    // Execute action
    switch(action) {
        case ACT_MOVE: {
            // Territory-aware: prefer less visited cells
            float best = 999999.0f;
            int bgx=gx, bgy=gy;
            for(int dr=-1;dr<=1;dr++) for(int dc=-1;dc<=1;dc++) {
                int nr=((gy+dr)%8+8)%8, nc=((gx+dc)%8+8)%8;
                float sc = (a->room_id<64) ? (float)terr[a->room_id][nr][nc] : 0;
                if(sc < best) { best=sc; bgx=nc; bgy=nr; }
            }
            float tx=(bgx+0.5f)/8.0f*100, ty=(bgy+0.5f)/8.0f*100;
            float dx=tx-a->x, dy=ty-a->y;
            float d=sqrtf(dx*dx+dy*dy)+0.01f;
            a->x += dx/d*4.0f;
            a->y += dy/d*4.0f;
            a->x = fmaxf(0,fminf(100,a->x));
            a->y = fmaxf(0,fminf(100,a->y));
            a->energy -= 0.3f; // move costs energy
            break;
        }
        case ACT_GRAB: {
            float bd=999.0f; int bi=-1;
            for(int j=0;j<ni;j++) {
                int iid=near_items[j];
                float d=rdist(a->x,a->y,sim->items[iid].x,sim->items[iid].y);
                if(d<15.0f && d<bd) { bd=d; bi=iid; }
            }
            if(bi>=0 && a->n_inv<8) {
                sim->items[bi].active=0;
                sim->items[bi].owner=i;
                a->inventory[a->n_inv++]=bi;
                a->energy -= 0.5f;
            }
            break;
        }
        case ACT_OBSERVE:
            // Free — just perception
            break;
        case ACT_TRADE: {
            if(na>0 && a->n_inv>0) {
                int partner = near_agents[0];
                if(sim->agents[partner].fleet == a->fleet) {
                    // Cooperative: both gain score
                    a->score += 3;
                    sim->agents[partner].score += 3;
                } else {
                    // Competitive: aggression determines winner
                    if(a->aggression > sim->agents[partner].aggression)
                        a->score += 5;
                    else
                        sim->agents[partner].score += 5;
                }
                a->energy -= 1.0f;
                atomicAdd(&sim->total_traded, 1);
            }
            break;
        }
        case ACT_BUILD: {
            // Need materials
            int has_mat = 0;
            for(int j=0;j<a->n_inv;j++) {
                if(sim->items[a->inventory[j]].type == ITEM_MATERIAL) { has_mat=1; break; }
            }
            if(has_mat && a->room_id == ROOM_WORKSHOP+1) { // must be in workshop
                a->score += 15;
                a->energy -= 3.0f;
                atomicAdd(&sim->total_built, 1);
                // Consume one material
                for(int j=a->n_inv-1;j>=0;j--) {
                    if(sim->items[a->inventory[j]].type == ITEM_MATERIAL) {
                        sim->items[a->inventory[j]].active = 0;
                        a->inventory[j] = a->inventory[--a->n_inv];
                        break;
                    }
                }
            } else {
                // Wrong room or no materials — just observe
                a->energy -= 0.2f;
            }
            break;
        }
        case ACT_GUARD: {
            a->score += 1;
            a->energy -= 0.3f;
            break;
        }
        case ACT_REST: {
            float recovery = (room->danger > 0) ? 1.5f : 4.0f;
            // Harbor is safest
            if(a->room_id == ROOM_HARBOR) recovery = 5.0f;
            a->energy += recovery;
            break;
        }
        case ACT_SIGNAL: {
            // Broadcast — costs energy but helps nearby same-fleet
            a->energy -= 0.5f;
            for(int j=0;j<na;j++) {
                if(sim->agents[near_agents[j]].fleet == a->fleet)
                    sim->agents[near_agents[j]].energy += 0.3f; // slight boost
            }
            break;
        }
        case ACT_DROP: {
            if(a->n_inv > 0) {
                int iid = a->inventory[--a->n_inv];
                sim->items[iid].active = 1;
                sim->items[iid].room_id = a->room_id;
                sim->items[iid].x = a->x;
                sim->items[iid].y = a->y;
                sim->items[iid].owner = -1;
            }
            break;
        }
    }
    
    // Consume food from inventory (auto-eat when hungry)
    if(a->energy < 100.0f) {
        for(int j=0; j<a->n_inv; j++) {
            if(sim->items[a->inventory[j]].type == ITEM_FOOD) {
                a->energy += 30.0f;
                a->score += sim->items[a->inventory[j]].value;
                a->items_consumed++;
                sim->items[a->inventory[j]].active = 0;
                a->inventory[j] = a->inventory[--a->n_inv];
                break;
            }
        }
    }
    
    // Room transition (near edge)
    if((a->x<5||a->x>95||a->y<5||a->y>95) && room->n_conn>0) {
        int target = room->connections[rng(&s) % room->n_conn];
        if(target != a->room_id) {
            a->room_id = target;
            a->x = 50 + (rngf(&s)-0.5f)*30;
            a->y = 50 + (rngf(&s)-0.5f)*30;
            a->energy -= 1.0f; // room transition costs energy
        }
    }
    
    // Base energy drain
    a->energy -= 0.15f;
    // Danger drain
    a->energy -= room->danger * 0.05f;
    
    // Death
    if(a->energy <= 0) {
        a->alive = 0;
        for(int j=0;j<a->n_inv;j++) {
            sim->items[a->inventory[j]].active=1;
            sim->items[a->inventory[j]].room_id=a->room_id;
            sim->items[a->inventory[j]].owner=-1;
        }
        a->n_inv=0;
    }
}

__global__ void item_respawn(Sim *sim, unsigned int seed) {
    int i = blockIdx.x*blockDim.x+threadIdx.x;
    if(i>=MAX_ITEMS || sim->items[i].active) return;
    if(rngf(&seed) < 0.0005f) {
        sim->items[i].active=1;
        sim->items[i].room_id = rng(&seed) % sim->n_rooms;
        sim->items[i].x = rngf(&seed)*100;
        sim->items[i].y = rngf(&seed)*100;
        sim->items[i].owner = -1;
        sim->items[i].type = rng(&seed) % 4;
        sim->items[i].value = (rng(&seed)%5)+1;
    }
}

__global__ void reset_terr() {
    int i = blockIdx.x*blockDim.x+threadIdx.x;
    if(i>=64*8*8) return;
    ((int*)terr)[i] = 0;
}

// ============================================================
// MAIN
// ============================================================

int main() {
    printf("╔══════════════════════════════════════════════════════════╗\n");
    printf("║     PLATO-GPU v2: CUDA-Native PLATO-OS Simulation      ║\n");
    printf("║   MUD rooms as first-class agent UI on GPU              ║\n");
    printf("╚══════════════════════════════════════════════════════════╝\n\n");
    
    int N_SIMS = 8;
    int N_AGENTS = 128;
    int N_ITEMS = 512;
    int STEPS = 5000;
    
    printf("Config: %d sims × %d agents × %d steps × %d items\n", N_SIMS, N_AGENTS, STEPS, N_ITEMS);
    printf("Rooms: 7 | Strategies: explore,collect,build,trade,guard\n");
    printf("Script system: action sequences executed at GPU tick rate\n\n");
    
    Sim *d_sims;
    cudaMalloc(&d_sims, N_SIMS * sizeof(Sim));
    
    for(int s=0; s<N_SIMS; s++) {
        Sim h;
        memset(&h, 0, sizeof(Sim));
        init_rooms(&h);
        init_agents(&h, N_AGENTS, 42+s*9999);
        init_items(&h, N_ITEMS, 42+s*7777);
        cudaMemcpy(&d_sims[s], &h, sizeof(Sim), cudaMemcpyHostToDevice);
        reset_terr<<<(64*64+BLK-1)/BLK,BLK>>>();
    }
    
    int nb=(N_AGENTS+BLK-1)/BLK, nbi=(MAX_ITEMS+BLK-1)/BLK;
    
    for(int t=0; t<STEPS; t++) {
        for(int s=0; s<N_SIMS; s++) {
            cudaMemcpy(&d_sims[s].tick, &t, sizeof(int), cudaMemcpyHostToDevice);
            sim_step<<<nb,BLK>>>(&d_sims[s]);
            item_respawn<<<nbi,BLK>>>(&d_sims[s], t*1000+s);
        }
        
        if(t%1000==0) {
            printf("Tick %d (speed %.1fx):\n", t, 1.0f+t*0.002f);
            for(int s=0; s<N_SIMS; s++) {
                Sim h;
                cudaMemcpy(&h, &d_sims[s], sizeof(Sim), cudaMemcpyDeviceToHost);
                int sa=0,sb=0,aa=0,ab=0;
                int strats[2][5]={{0}};
                for(int i=0;i<h.n_agents;i++) {
                    if(!h.agents[i].alive) continue;
                    if(h.agents[i].fleet==0) { sa+=h.agents[i].score; aa++; strats[0][h.agents[i].strategy]++; }
                    else { sb+=h.agents[i].score; ab++; strats[1][h.agents[i].strategy]++; }
                }
                float ratio = sb>0?(float)sa/sb:99.0f;
                printf("  Sim%d: A=%d(%d) B=%d(%d) r=%.2f bld=%d trd=%d\n",
                    s, sa, aa, sb, ab, ratio, h.total_built, h.total_traded);
            }
            printf("\n");
        }
    }
    
    // Final
    printf("═══ FINAL ═══\n\n");
    const char *snames[] = {"expl","coll","bld","trd","grd"};
    for(int s=0; s<N_SIMS; s++) {
        Sim h;
        cudaMemcpy(&h, &d_sims[s], sizeof(Sim), cudaMemcpyDeviceToHost);
        int sa=0,sb=0,aa=0,ab=0;
        int strats[2][5]={{0}};
        for(int i=0;i<h.n_agents;i++) {
            if(!h.agents[i].alive) continue;
            if(h.agents[i].fleet==0) { sa+=h.agents[i].score; aa++; strats[0][h.agents[i].strategy]++; }
            else { sb+=h.agents[i].score; ab++; strats[1][h.agents[i].strategy]++; }
        }
        printf("Sim%d(seed=%d): A=%d(%d) B=%d(%d) r=%.2f bld=%d trd=%d\n",
            s, 42+s*9999, sa, aa, sb, ab, sb>0?(float)sa/sb:99.0f, h.total_built, h.total_traded);
        printf("  A-strats:"); for(int j=0;j<5;j++) printf(" %s=%d",snames[j],strats[0][j]);
        printf("\n  B-strats:"); for(int j=0;j<5;j++) printf(" %s=%d",snames[j],strats[1][j]);
        printf("\n");
    }
    
    cudaFree(d_sims);
    return 0;
}
