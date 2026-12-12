/*
 * XRG (X Resource Graph):  A system resource grapher for Mac OS X.
 * Copyright (C) 2002-2022 Gaucho Software, LLC.
 * You can view the complete license in the LICENSE file in the root
 * of the source tree.
 *
 * This program is free software; you can redistribute it and/or
 * modify it under the terms of the GNU General Public License
 * as published by the Free Software Foundation; either version 2
 * of the License, or (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program; if not, write to the Free Software
 * Foundation, Inc., 59 Temple Place - Suite 330, Boston, MA  02111-1307, USA.
 *
 */

//
//  XRGNetMiner.m
//

#import "XRGNetMiner.h"
#import <mach/mach.h>
#import <mach/mach_error.h>
#include <sys/types.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <net/if_mib.h>
//#include <kvm.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <net/if_var.h>
#include <net/route.h>
#include <err.h>

/// Tunnels (VPNs), bridges, and virtual machine links carry traffic that also passes
/// through a physical interface such as en0, so adding them to a total counts it twice.
static BOOL XRGIsVirtualInterface(const char *name) {
    static const char * const prefixes[] = { "utun", "ipsec", "ppp", "tun", "tap", "gif", "stf", "bridge", "vmenet", "vmnet", "feth" };
    for (size_t i = 0; i < sizeof(prefixes) / sizeof(prefixes[0]); i++) {
        if (strncmp(name, prefixes[i], strlen(prefixes[i])) == 0) return YES;
    }
    return NO;
}

@interface XRGNetMiner ()
@property NSInteger numSamples;
@property NSDate *lastUpdate;
@end

@implementation XRGNetMiner

- (instancetype)init {
    if (self = [super init]) {
        self.totalBytesSinceBoot = 0;
        self.totalBytesSinceLoad = 0;
        networkInterfaces = [[NSMutableArray alloc] init];
        
        _numInterfaces = 0;
        
        // set mib variable for the BSD network stats routines
        mib[0] = CTL_NET;
        mib[1] = PF_ROUTE;
        mib[2] = 0;
        mib[3] = 0;
        mib[4] = NET_RT_IFLIST;
        mib[5] = 0;
        
        firstTimeStats = YES;
        
        self.monitorNetworkInterface = @"All";
        
        // flush out the first spike
        [self setCurrentBandwidth];
        [self.rxValues setAllValues:0];
        [self.txValues setAllValues:0];
        [self.totalValues setAllValues:0];
    }
    return self;
}

- (void)getLatestNetInfo {
    if (!self.lastUpdate) {
        self.lastUpdate = [NSDate dateWithTimeIntervalSinceNow:-1];
    }
    NSTimeInterval interval = -[self.lastUpdate timeIntervalSinceNow];
    self.lastUpdate = [NSDate date];
    
    if (!firstTimeStats) {
        self.totalBytesSinceLoad += i_net.bytes_delta + o_net.bytes_delta;
        
        if (self.totalBytesSinceBoot == 0) {
            self.totalBytesSinceBoot = i_net.bytes + o_net.bytes;
        }
        else {
            self.totalBytesSinceBoot += i_net.bytes_delta + o_net.bytes_delta;
        }
    }
    else {
        firstTimeStats = NO;
    }
    
    [self setCurrentBandwidth];
    
    sendBytes = o_net.bytes_delta / interval;
    recvBytes = i_net.bytes_delta / interval;
    
    NSInteger totalBandwidth = sendBytes + recvBytes;
    [self.rxValues setNextValue:recvBytes];
    [self.txValues setNextValue:sendBytes];
    [self.totalValues setNextValue:totalBandwidth];
}

- (void)setDataSize:(NSInteger)newNumSamples {
    if (newNumSamples < 0) return;
    
    if (!self.rxValues) {
        _rxValues = [[XRGDataSet alloc] init];
    }
    if (!self.txValues) {
        _txValues = [[XRGDataSet alloc] init];
    }
    if (!self.totalValues) {
        _totalValues = [[XRGDataSet alloc] init];
    }
    
    [self.rxValues resize:newNumSamples];
    [self.txValues resize:newNumSamples];
    [self.totalValues resize:newNumSamples];
    
    self.numSamples  = newNumSamples;
}

- (CGFloat)maxBandwidth {
    return [self.totalValues max];
}

- (CGFloat)currentTX {
    return [self.txValues currentValue];
}

- (CGFloat)currentRX {
    return [self.rxValues currentValue];
}

- (void)reset {
    [self.rxValues reset];
    [self.txValues reset];
    [self.totalValues reset];
}

- (void)setCurrentBandwidth {
    i_net.bytes = i_net.bytes_delta = 0;
    o_net.bytes = o_net.bytes_delta = 0;
    
    // Get the bandwidth for every interface.
    [self getInterfacesBandwidth];
    
    // Now find out which interface we want to monitor and set the stats.
    char *s = (char *)[self.monitorNetworkInterface cStringUsingEncoding:NSUTF8StringEncoding];
    BOOL all = (strcmp("All", s) == 0);
    for (NSInteger i = 0; i < _numInterfaces; i++) {
        if (strcmp("lo0", s) == 0) continue;
        if (all && XRGIsVirtualInterface(_interfaceStats[i].if_name)) continue;
        
        if (all || strcmp(s, _interfaceStats[i].if_name) == 0) {
            i_net.bytes += _interfaceStats[i].if_in.bytes;
            i_net.bytes_delta += _interfaceStats[i].if_in.bytes_delta;
            
            o_net.bytes += _interfaceStats[i].if_out.bytes;
            o_net.bytes_delta += _interfaceStats[i].if_out.bytes_delta;
        }
    }
}

// Reads per-interface byte counters from the interface MIB (net.link.generic.ifdata).
// These are true 64-bit counters. The routing-socket API used previously
// (NET_RT_IFLIST / NET_RT_IFLIST2) reports counters truncated to 32 bits on
// current macOS, so totals wrapped every 4 GB.
- (void)getInterfacesBandwidth {
    int ifCount = 0;
    size_t len = sizeof(ifCount);
    int countMib[5] = { CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_SYSTEM, IFMIB_IFCOUNT };
    if (sysctl(countMib, 5, &ifCount, &len, NULL, 0) < 0)
        return;

    // Interface indexes can have gaps, so scan a little past the count.
    int found = 0;
    for (int index = 1; found < ifCount && index <= ifCount + 64; index++) {
        struct ifmibdata data;
        len = sizeof(data);
        int dataMib[6] = { CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_IFDATA, index, IFDATA_GENERAL };
        if (sysctl(dataMib, 6, &data, &len, NULL, 0) < 0)
            continue;
        found++;

        if (!(data.ifmd_flags & IFF_UP))
            continue;

        [self setInterfaceBandwidth:data.ifmd_name
                            inBytes:(UInt64)data.ifmd_data.ifi_ibytes
                           outBytes:(UInt64)data.ifmd_data.ifi_obytes];
    }
}

- (void)setInterfaceBandwidth:(char *)interface_name inBytes:(UInt64)in_bytes outBytes:(UInt64)out_bytes {
    bool zeroDelta = NO;
    if (in_bytes == 0 || out_bytes == 0) {
        // Patch for bug noticed in ppp0 when making a second+ connection (4Gb would be added to inbytes and outbytes).
        // As far as I can tell, this is a bug in Apple's code.
        zeroDelta = YES;
    }
    
    if (strncmp(interface_name, "lo0", 32) == 0) {
        // Don't record the loopback interface.
        return;
    }

    if (_numInterfaces == 0) {
        _interfaceStats = (network_interface_stats *)malloc(sizeof(network_interface_stats));
        
        strncpy(_interfaceStats[0].if_name, interface_name, 32);
        
        _interfaceStats[0].if_in.bytes           = in_bytes;
        _interfaceStats[0].if_in.bytes_prev      = 0;
        _interfaceStats[0].if_in.bytes_delta     = zeroDelta ? 0 : in_bytes;
        _interfaceStats[0].if_in.bsd_bytes       = in_bytes;
        _interfaceStats[0].if_in.bsd_bytes_prev  = 0;
        
        _interfaceStats[0].if_out.bytes          = out_bytes;
        _interfaceStats[0].if_out.bytes_prev     = 0;
        _interfaceStats[0].if_out.bytes_delta    = zeroDelta ? 0 : out_bytes;
        _interfaceStats[0].if_out.bsd_bytes      = out_bytes;
        _interfaceStats[0].if_out.bsd_bytes_prev = 0;
        
        [networkInterfaces addObject:@(interface_name)];
        _numInterfaces++;
    }
    else {
        BOOL found = NO;
        NSInteger i;
        
        // Check through our interface array for the named interface
        for (i = 0; i < _numInterfaces; i++) {
            if (strcmp(interface_name, _interfaceStats[i].if_name) == 0) {
                found = YES;
                break;
            }
        }
        
        if (found) {
            // We found the interface, the index is i.
            // Update the in-bound stats
            _interfaceStats[i].if_in.bsd_bytes_prev = _interfaceStats[i].if_in.bsd_bytes;
            _interfaceStats[i].if_in.bsd_bytes      = in_bytes;
            
            if (zeroDelta) {
                _interfaceStats[i].if_in.bytes_delta = 0;
            }
            else if (_interfaceStats[i].if_in.bsd_bytes < _interfaceStats[i].if_in.bsd_bytes_prev) {
                // 64-bit counters don't wrap in practice; a drop means the interface counter was reset.
                _interfaceStats[i].if_in.bytes_delta = _interfaceStats[i].if_in.bsd_bytes;
            }
            else {
                _interfaceStats[i].if_in.bytes_delta = _interfaceStats[i].if_in.bsd_bytes -
                _interfaceStats[i].if_in.bsd_bytes_prev;
            }
            
            _interfaceStats[i].if_in.bytes_prev     = _interfaceStats[i].if_in.bytes;
            _interfaceStats[i].if_in.bytes         += _interfaceStats[i].if_in.bytes_delta;
            
            // Update the out-bound stats
            _interfaceStats[i].if_out.bsd_bytes_prev = _interfaceStats[i].if_out.bsd_bytes;
            _interfaceStats[i].if_out.bsd_bytes      = out_bytes;
            
            if (zeroDelta) {
                _interfaceStats[i].if_out.bytes_delta = 0;
            }
            else if (_interfaceStats[i].if_out.bsd_bytes < _interfaceStats[i].if_out.bsd_bytes_prev) {
                // 64-bit counters don't wrap in practice; a drop means the interface counter was reset.
                _interfaceStats[i].if_out.bytes_delta = _interfaceStats[i].if_out.bsd_bytes;
            }
            else {
                _interfaceStats[i].if_out.bytes_delta = _interfaceStats[i].if_out.bsd_bytes -
                _interfaceStats[i].if_out.bsd_bytes_prev;
            }
            
            _interfaceStats[i].if_out.bytes_prev     = _interfaceStats[i].if_out.bytes;
            _interfaceStats[i].if_out.bytes         += _interfaceStats[i].if_out.bytes_delta;
        }
        else {
            // need to add an interface.
            network_interface_stats *new_stats = malloc((_numInterfaces + 1) * sizeof(network_interface_stats));
            
            // move the data to the new array
            for (i = 0; i < _numInterfaces; i++) {
                strncpy(new_stats[i].if_name, _interfaceStats[i].if_name, 32);
                
                new_stats[i].if_in.bytes           = _interfaceStats[i].if_in.bytes;
                new_stats[i].if_in.bytes_prev      = _interfaceStats[i].if_in.bytes_prev;
                new_stats[i].if_in.bytes_delta     = _interfaceStats[i].if_in.bytes_delta;
                new_stats[i].if_in.bsd_bytes       = _interfaceStats[i].if_in.bsd_bytes;
                new_stats[i].if_in.bsd_bytes_prev  = _interfaceStats[i].if_in.bsd_bytes_prev;
                
                new_stats[i].if_out.bytes          = _interfaceStats[i].if_out.bytes;
                new_stats[i].if_out.bytes_prev     = _interfaceStats[i].if_out.bytes_prev;
                new_stats[i].if_out.bytes_delta    = _interfaceStats[i].if_out.bytes_delta;
                new_stats[i].if_out.bsd_bytes      = _interfaceStats[i].if_out.bsd_bytes;
                new_stats[i].if_out.bsd_bytes_prev = _interfaceStats[i].if_out.bsd_bytes_prev;
            }
            
            // free interfaceStats and set it equal to new_stats
            free(_interfaceStats);
            _interfaceStats = new_stats;
            
            strncpy(_interfaceStats[_numInterfaces].if_name, interface_name, 32);
            
            _interfaceStats[_numInterfaces].if_in.bytes           = in_bytes;
            _interfaceStats[_numInterfaces].if_in.bytes_prev      = 0;
            _interfaceStats[_numInterfaces].if_in.bytes_delta     = in_bytes;
            _interfaceStats[_numInterfaces].if_in.bsd_bytes       = in_bytes;
            _interfaceStats[_numInterfaces].if_in.bsd_bytes_prev  = 0;
            
            _interfaceStats[_numInterfaces].if_out.bytes          = out_bytes;
            _interfaceStats[_numInterfaces].if_out.bytes_prev     = 0;
            _interfaceStats[_numInterfaces].if_out.bytes_delta    = out_bytes;
            _interfaceStats[_numInterfaces].if_out.bsd_bytes      = out_bytes;
            _interfaceStats[_numInterfaces].if_out.bsd_bytes_prev = 0;
            
            [networkInterfaces addObject:@(interface_name)];
            _numInterfaces++;
        }
    }
}

- (NSArray *)networkInterfaces {
    return [NSArray arrayWithArray:networkInterfaces];
}

@end
