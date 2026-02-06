#!/bin/bash
# ============================================================
# setup_perf.sh — Configuration système pour miner SnapCoin
# À exécuter en root AVANT de lancer le miner
# ============================================================
#
# Gains estimés :
#   - Huge pages (1GB) : 8-15% (élimine les TLB misses sur le dataset RandomX 2GB)
#   - CPU governor perf : 2-5% (fréquence max constante, pas de ramp-up)
#   - vm.swappiness=1   : évite le swap du dataset
#
# Usage:
#   sudo ./setup_perf.sh          # configure tout
#   sudo ./setup_perf.sh --reset  # remet les valeurs par défaut

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

if [[ $EUID -ne 0 ]]; then
    echo -e "${RED}[ERROR] Ce script doit être exécuté en root (sudo)${NC}"
    exit 1
fi

if [[ "${1:-}" == "--reset" ]]; then
    echo -e "${YELLOW}[RESET] Restauration des valeurs par défaut...${NC}"

    # Disable 1GB huge pages
    echo 0 > /sys/kernel/mm/hugepages/hugepages-1048576kB/nr_hugepages 2>/dev/null || true

    # Disable 2MB huge pages
    echo 0 > /sys/kernel/mm/hugepages/hugepages-2048kB/nr_hugepages 2>/dev/null || true

    # Reset THP
    echo madvise > /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || true

    # Reset governor
    for cpu in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
        echo schedutil > "$cpu" 2>/dev/null || true
    done

    # Reset swappiness
    sysctl -w vm.swappiness=60 > /dev/null

    echo -e "${GREEN}[OK] Valeurs par défaut restaurées${NC}"
    exit 0
fi

echo "============================================================"
echo " SnapCoin Miner — Configuration Performance"
echo "============================================================"
echo

# ---------------------------------------------------------------
# 1) Huge Pages — LE plus gros gain pour RandomX
# ---------------------------------------------------------------
# RandomX utilise un dataset de 2GB + scratchpads de 2MB par thread.
# Sans huge pages: ~500K page faults 4KB → TLB misses massifs
# Avec 1GB pages: seulement 2 TLB entries pour le dataset!

TOTAL_THREADS=$(nproc)
PHYS_CORES=$((TOTAL_THREADS / 2))
# Dataset = 2GB + overhead, on réserve 3GB en 1GB pages
NEED_1G=3
# Scratchpad 2MB par thread + marge
NEED_2M=$((PHYS_CORES + 4))

echo -e "${YELLOW}[1/4] Configuration Huge Pages${NC}"
echo "     Cores physiques détectés: ${PHYS_CORES}"

# Try 1GB huge pages first (best for RandomX dataset)
if [ -d /sys/kernel/mm/hugepages/hugepages-1048576kB ]; then
    CURRENT_1G=$(cat /sys/kernel/mm/hugepages/hugepages-1048576kB/nr_hugepages)
    if [ "$CURRENT_1G" -lt "$NEED_1G" ]; then
        echo "     Allocation de ${NEED_1G} × 1GB huge pages..."
        echo $NEED_1G > /sys/kernel/mm/hugepages/hugepages-1048576kB/nr_hugepages
        ACTUAL=$(cat /sys/kernel/mm/hugepages/hugepages-1048576kB/nr_hugepages)
        if [ "$ACTUAL" -ge "$NEED_1G" ]; then
            echo -e "     ${GREEN}✓ ${ACTUAL} × 1GB huge pages allouées${NC}"
        else
            echo -e "     ${YELLOW}⚠ Seulement ${ACTUAL}/${NEED_1G} 1GB pages (mémoire fragmentée?)${NC}"
            echo "     Essai avec 2MB pages à la place..."
        fi
    else
        echo -e "     ${GREEN}✓ ${CURRENT_1G} × 1GB huge pages déjà configurées${NC}"
    fi
else
    echo -e "     ${YELLOW}⚠ 1GB huge pages non supportées par ce kernel${NC}"
fi

# 2MB huge pages (for scratchpads + fallback)
if [ -d /sys/kernel/mm/hugepages/hugepages-2048kB ]; then
    CURRENT_2M=$(cat /sys/kernel/mm/hugepages/hugepages-2048kB/nr_hugepages)
    NEED_2M_TOTAL=$((NEED_2M))
    ACTUAL_1G=$(cat /sys/kernel/mm/hugepages/hugepages-1048576kB/nr_hugepages 2>/dev/null || echo 0)
    if [ "$ACTUAL_1G" -lt "$NEED_1G" ]; then
        # 1GB pages failed, compensate with 2MB pages
        MISSING_GB=$((NEED_1G - ACTUAL_1G))
        NEED_2M_TOTAL=$((NEED_2M + MISSING_GB * 512))
    fi
    if [ "$CURRENT_2M" -lt "$NEED_2M_TOTAL" ]; then
        echo "     Allocation de ${NEED_2M_TOTAL} × 2MB huge pages..."
        echo $NEED_2M_TOTAL > /sys/kernel/mm/hugepages/hugepages-2048kB/nr_hugepages
        ACTUAL_2M=$(cat /sys/kernel/mm/hugepages/hugepages-2048kB/nr_hugepages)
        echo -e "     ${GREEN}✓ ${ACTUAL_2M} × 2MB huge pages allouées${NC}"
    else
        echo -e "     ${GREEN}✓ ${CURRENT_2M} × 2MB huge pages déjà configurées${NC}"
    fi
fi

# Enable Transparent Huge Pages (fallback for allocations that don't use mmap)
echo always > /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || true
echo -e "     ${GREEN}✓ Transparent Huge Pages: always${NC}"

echo

# ---------------------------------------------------------------
# 2) CPU Governor → performance
# ---------------------------------------------------------------
echo -e "${YELLOW}[2/4] CPU Governor → performance${NC}"
CHANGED=0
for gov in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
    if [ -f "$gov" ]; then
        CURRENT=$(cat "$gov")
        if [ "$CURRENT" != "performance" ]; then
            echo performance > "$gov" 2>/dev/null || true
            CHANGED=$((CHANGED + 1))
        fi
    fi
done
if [ $CHANGED -gt 0 ]; then
    echo -e "     ${GREEN}✓ ${CHANGED} CPUs passés en mode performance${NC}"
else
    echo -e "     ${GREEN}✓ Tous les CPUs déjà en mode performance${NC}"
fi
echo

# ---------------------------------------------------------------
# 3) VM tuning
# ---------------------------------------------------------------
echo -e "${YELLOW}[3/4] VM Tuning${NC}"
sysctl -w vm.swappiness=1 > /dev/null 2>&1
echo -e "     ${GREEN}✓ vm.swappiness=1 (évite le swap du dataset)${NC}"
sysctl -w vm.nr_overcommit_hugepages=128 > /dev/null 2>&1 || true
echo

# ---------------------------------------------------------------
# 4) Résumé
# ---------------------------------------------------------------
echo -e "${YELLOW}[4/4] Résumé${NC}"
echo "     1GB pages : $(cat /sys/kernel/mm/hugepages/hugepages-1048576kB/nr_hugepages 2>/dev/null || echo N/A)"
echo "     2MB pages : $(cat /sys/kernel/mm/hugepages/hugepages-2048kB/nr_hugepages 2>/dev/null || echo N/A)"
echo "     THP       : $(cat /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || echo N/A)"
echo "     Governor  : $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo N/A)"
echo "     Swappiness: $(sysctl -n vm.swappiness)"
echo
echo -e "${GREEN}============================================================"
echo " Configuration terminée! Lancez le miner normalement."
echo " Pour annuler: sudo ./setup_perf.sh --reset"
echo "============================================================${NC}"
