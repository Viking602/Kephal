package ui

import (
	"bytes"
	"fmt"
	"image"
	"image/color"
	"image/png"
	"math"
	"strings"
	"sync"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

// Kephal v6 ("创世涡心") calligraphic infinity-kephal + 4-point creation star geometry
// (native viewBox 0 0 100 50, 2:1 aspect ratio) and Apple-style continuous squircle
// (100x100) for Strategy C theme-adaptive Dock & window app icons.
const (
	kephalV6SquirclePath = `M100.00,50.00 L99.99,61.64 L99.97,65.36 L99.94,68.06 L99.89,70.26 L99.83,72.14 L99.75,73.81 L99.66,75.31 L99.56,76.68 L99.44,77.94 L99.31,79.12 L99.17,80.22 L99.01,81.26 L98.83,82.24 L98.64,83.17 L98.44,84.05 L98.22,84.89 L97.99,85.69 L97.74,86.46 L97.48,87.19 L97.20,87.89 L96.91,88.57 L96.60,89.21 L96.28,89.83 L95.94,90.43 L95.58,91.00 L95.20,91.54 L94.81,92.07 L94.40,92.58 L93.97,93.06 L93.53,93.53 L93.06,93.97 L92.58,94.40 L92.07,94.81 L91.54,95.20 L91.00,95.58 L90.43,95.94 L89.83,96.28 L89.21,96.60 L88.57,96.91 L87.89,97.20 L87.19,97.48 L86.46,97.74 L85.69,97.99 L84.89,98.22 L84.05,98.44 L83.17,98.64 L82.24,98.83 L81.26,99.01 L80.22,99.17 L79.12,99.31 L77.94,99.44 L76.68,99.56 L75.31,99.66 L73.81,99.75 L72.14,99.83 L70.26,99.89 L68.06,99.94 L65.36,99.97 L61.64,99.99 L50.00,100.00 L38.36,99.99 L34.64,99.97 L31.94,99.94 L29.74,99.89 L27.86,99.83 L26.19,99.75 L24.69,99.66 L23.32,99.56 L22.06,99.44 L20.88,99.31 L19.78,99.17 L18.74,99.01 L17.76,98.83 L16.83,98.64 L15.95,98.44 L15.11,98.22 L14.31,97.99 L13.54,97.74 L12.81,97.48 L12.11,97.20 L11.43,96.91 L10.79,96.60 L10.17,96.28 L9.57,95.94 L9.00,95.58 L8.46,95.20 L7.93,94.81 L7.42,94.40 L6.94,93.97 L6.47,93.53 L6.03,93.06 L5.60,92.58 L5.19,92.07 L4.80,91.54 L4.42,91.00 L4.06,90.43 L3.72,89.83 L3.40,89.21 L3.09,88.57 L2.80,87.89 L2.52,87.19 L2.26,86.46 L2.01,85.69 L1.78,84.89 L1.56,84.05 L1.36,83.17 L1.17,82.24 L0.99,81.26 L0.83,80.22 L0.69,79.12 L0.56,77.94 L0.44,76.68 L0.34,75.31 L0.25,73.81 L0.17,72.14 L0.11,70.26 L0.06,68.06 L0.03,65.36 L0.01,61.64 L0.00,50.00 L0.01,38.36 L0.03,34.64 L0.06,31.94 L0.11,29.74 L0.17,27.86 L0.25,26.19 L0.34,24.69 L0.44,23.32 L0.56,22.06 L0.69,20.88 L0.83,19.78 L0.99,18.74 L1.17,17.76 L1.36,16.83 L1.56,15.95 L1.78,15.11 L2.01,14.31 L2.26,13.54 L2.52,12.81 L2.80,12.11 L3.09,11.43 L3.40,10.79 L3.72,10.17 L4.06,9.57 L4.42,9.00 L4.80,8.46 L5.19,7.93 L5.60,7.42 L6.03,6.94 L6.47,6.47 L6.94,6.03 L7.42,5.60 L7.93,5.19 L8.46,4.80 L9.00,4.42 L9.57,4.06 L10.17,3.72 L10.79,3.40 L11.43,3.09 L12.11,2.80 L12.81,2.52 L13.54,2.26 L14.31,2.01 L15.11,1.78 L15.95,1.56 L16.83,1.36 L17.76,1.17 L18.74,0.99 L19.78,0.83 L20.88,0.69 L22.06,0.56 L23.32,0.44 L24.69,0.34 L26.19,0.25 L27.86,0.17 L29.74,0.11 L31.94,0.06 L34.64,0.03 L38.36,0.01 L50.00,0.00 L61.64,0.01 L65.36,0.03 L68.06,0.06 L70.26,0.11 L72.14,0.17 L73.81,0.25 L75.31,0.34 L76.68,0.44 L77.94,0.56 L79.12,0.69 L80.22,0.83 L81.26,0.99 L82.24,1.17 L83.17,1.36 L84.05,1.56 L84.89,1.78 L85.69,2.01 L86.46,2.26 L87.19,2.52 L87.89,2.80 L88.57,3.09 L89.21,3.40 L89.83,3.72 L90.43,4.06 L91.00,4.42 L91.54,4.80 L92.07,5.19 L92.58,5.60 L93.06,6.03 L93.53,6.47 L93.97,6.94 L94.40,7.42 L94.81,7.93 L95.20,8.46 L95.58,9.00 L95.94,9.57 L96.28,10.17 L96.60,10.79 L96.91,11.43 L97.20,12.11 L97.48,12.81 L97.74,13.54 L97.99,14.31 L98.22,15.11 L98.44,15.95 L98.64,16.83 L98.83,17.76 L99.01,18.74 L99.17,19.78 L99.31,20.88 L99.44,22.06 L99.56,23.32 L99.66,24.69 L99.75,26.19 L99.83,27.86 L99.89,29.74 L99.94,31.94 L99.97,34.64 L99.99,38.36 Z`
	kephalV6SmLoopPath   = `M45.41,17.43 43.74,16.10 41.97,14.79 40.25,13.64 38.41,12.54 36.66,11.61 34.78,10.75 32.76,9.98 30.88,9.39 28.90,8.92 27.11,8.62 25.24,8.43 23.31,8.37 21.32,8.45 20.31,8.56 19.28,8.71 18.26,8.90 17.22,9.14 15.50,9.66 14.47,10.04 13.46,10.47 11.79,11.32 10.82,11.90 10.18,12.32 9.25,13.00 8.65,13.48 7.78,14.26 7.23,14.80 6.43,15.66 5.93,16.27 5.22,17.22 4.78,17.88 4.18,18.90 3.81,19.61 3.32,20.70 3.03,21.45 2.56,22.98 2.30,24.16 2.17,24.96 2.02,26.57 2.02,28.19 2.08,29.00 2.23,30.21 2.38,31.01 2.67,32.19 2.91,32.97 3.33,34.12 3.66,34.87 4.20,35.96 4.60,36.67 5.26,37.70 5.73,38.36 6.48,39.31 7.02,39.92 7.86,40.79 8.44,41.34 9.36,42.12 10.31,42.84 11.29,43.51 11.96,43.92 12.98,44.49 14.02,45.01 15.08,45.46 16.15,45.87 17.22,46.21 18.30,46.51 19.37,46.75 20.45,46.95 21.52,47.09 22.58,47.19 23.97,47.26 26.02,47.22 27.03,47.14 28.34,46.99 30.24,46.64 32.06,46.19 33.80,45.63 35.73,44.88 37.54,44.02 39.25,43.08 40.85,42.07 42.56,40.86 44.16,39.58 45.65,38.27 47.04,36.92 48.50,35.37 49.00,34.80 48.65,33.88 48.17,32.90 47.62,32.03 47.00,31.26 46.31,30.56 45.53,29.95 44.66,29.40 44.19,29.15 43.40,28.80 41.24,30.51 39.14,32.00 37.16,33.23 36.15,33.79 35.12,34.31 34.08,34.78 33.19,35.14 32.12,35.52 31.21,35.80 30.10,36.08 29.16,36.26 28.02,36.42 27.06,36.50 26.09,36.53 25.12,36.50 24.15,36.41 23.18,36.27 22.22,36.06 21.45,35.84 20.51,35.51 19.77,35.20 18.86,34.74 18.16,34.32 17.16,33.61 16.37,32.94 15.50,32.05 14.85,31.24 14.16,30.18 13.68,29.24 13.29,28.25 12.99,27.23 12.80,26.18 12.71,25.10 12.73,24.02 12.87,22.94 13.11,21.87 13.46,20.82 13.91,19.81 14.46,18.84 15.11,17.91 15.84,17.05 16.65,16.25 17.52,15.52 18.46,14.86 19.45,14.28 20.48,13.77 21.76,13.26 22.86,12.92 24.20,12.61 25.33,12.42 26.68,12.29 28.04,12.25 29.39,12.30 30.73,12.42 32.04,12.62 33.12,12.83 34.18,13.09 35.23,13.39 36.46,13.79 37.46,14.16 38.64,14.65 39.79,15.17 40.92,15.72 43.28,17.02 45.89,18.64 46.96,19.37 47.26,19.02ZM59.83,30.25 61.66,31.63 63.60,32.94 65.48,34.05 67.29,34.96 69.20,35.77 71.01,36.39 72.92,36.87 73.92,37.06 74.94,37.21 76.78,37.36 77.86,37.38 78.69,37.36 79.80,37.28 80.65,37.18 82.38,36.87 83.53,36.57 84.41,36.30 85.28,36.00 86.15,35.64 87.58,34.95 88.99,34.14 90.36,33.20 91.41,32.35 92.66,31.18 93.59,30.15 94.46,29.05 95.25,27.88 95.79,26.97 96.12,26.34 96.71,25.04 97.19,23.69 97.57,22.31 97.83,20.91 97.97,19.49 97.99,18.08 97.89,16.67 97.66,15.28 97.50,14.60 97.21,13.60 96.97,12.95 96.57,12.00 96.27,11.38 95.76,10.48 94.99,9.35 94.57,8.81 93.90,8.05 93.43,7.56 92.68,6.88 92.16,6.45 91.34,5.85 90.78,5.48 89.91,4.97 88.39,4.24 86.82,3.66 85.21,3.22 83.57,2.93 82.58,2.82 81.59,2.76 79.95,2.75 78.97,2.80 77.99,2.90 76.39,3.14 74.51,3.55 72.69,4.09 70.94,4.73 69.25,5.47 67.37,6.42 65.60,7.47 63.92,8.58 62.33,9.74 60.63,11.12 59.04,12.53 57.38,14.14 55.63,15.98 56.14,17.21 56.39,17.68 56.93,18.55 57.23,18.95 57.89,19.68 58.62,20.33 59.02,20.63 59.89,21.18 60.54,21.51 62.65,19.45 64.78,17.51 66.81,15.84 67.93,14.99 68.91,14.31 69.91,13.66 70.92,13.07 71.94,12.52 72.99,12.03 74.04,11.60 74.93,11.29 76.01,10.99 77.09,10.77 78.18,10.63 79.07,10.58 80.14,10.62 81.01,10.72 82.03,10.95 82.85,11.22 83.63,11.57 84.37,11.99 85.06,12.50 85.69,13.08 86.25,13.73 86.74,14.45 87.14,15.23 87.46,16.07 87.72,17.14 87.82,18.07 87.81,19.22 87.69,20.20 87.40,21.38 87.05,22.35 86.61,23.30 85.95,24.41 85.31,25.28 84.44,26.27 83.64,27.03 82.60,27.86 81.48,28.60 80.31,29.24 79.09,29.78 77.84,30.22 76.77,30.52 75.49,30.78 74.20,30.96 72.91,31.05 71.63,31.05 70.15,30.97 68.91,30.82 67.48,30.56 66.09,30.23 64.72,29.82 63.40,29.36 61.63,28.62 60.86,28.92 60.36,29.15 59.89,29.40 59.27,29.78Z`
	kephalV6SmStarPath   = `M52.28,14.29 52.44,15.05 52.62,15.78 52.83,16.48 53.07,17.16 53.34,17.82 53.62,18.44 53.94,19.04 54.28,19.62 54.65,20.17 55.04,20.69 55.46,21.19 55.91,21.66 56.38,22.11 56.88,22.53 57.40,22.92 57.95,23.29 58.52,23.63 59.12,23.94 59.75,24.23 60.41,24.50 61.08,24.73 61.79,24.95 62.52,25.13 63.28,25.29 62.52,25.45 61.79,25.64 61.08,25.85 60.41,26.09 59.75,26.35 59.12,26.64 58.52,26.95 57.95,27.30 57.40,27.66 56.88,28.06 56.38,28.48 55.91,28.92 55.46,29.39 55.04,29.89 54.65,30.41 54.28,30.96 53.94,31.54 53.62,32.14 53.34,32.77 53.07,33.42 52.83,34.10 52.62,34.80 52.44,35.53 52.28,36.29 52.12,35.53 51.93,34.80 51.72,34.10 51.48,33.42 51.22,32.77 50.93,32.14 50.61,31.54 50.27,30.96 49.91,30.41 49.51,29.89 49.09,29.39 48.65,28.92 48.18,28.48 47.68,28.06 47.16,27.66 46.61,27.30 46.03,26.95 45.43,26.64 44.80,26.35 44.15,26.09 43.47,25.85 42.77,25.64 42.03,25.45 41.28,25.29 42.03,25.13 42.77,24.95 43.47,24.73 44.15,24.50 44.80,24.23 45.43,23.94 46.03,23.63 46.61,23.29 47.16,22.92 47.68,22.53 48.18,22.11 48.65,21.66 49.09,21.19 49.51,20.69 49.91,20.17 50.27,19.62 50.61,19.04 50.93,18.44 51.22,17.82 51.48,17.16 51.72,16.48 51.93,15.78 52.12,15.05Z`
	kephalV6LgLoopPath   = `M35.60,13.43 37.44,14.11 39.21,14.88 41.10,15.83 42.92,16.85 44.85,18.04 47.21,19.63 48.71,20.72 48.80,20.60 46.26,18.41 44.81,17.23 43.46,16.20 42.04,15.18 40.73,14.31 39.35,13.46 38.11,12.76 36.81,12.09 35.45,11.45 34.02,10.86 32.77,10.42 31.47,10.01 30.12,9.66 28.72,9.36 27.27,9.13 25.77,8.98 24.54,8.92 22.97,8.92 21.69,9.00 20.06,9.19 18.74,9.43 17.42,9.75 16.10,10.16 14.79,10.65 13.49,11.23 12.23,11.91 11.30,12.48 10.11,13.33 9.25,14.02 8.16,15.03 7.39,15.85 6.67,16.72 6.22,17.32 5.40,18.59 4.85,19.59 4.52,20.27 3.95,21.69 3.61,22.79 3.42,23.53 3.15,25.05 3.03,26.20 3.00,26.97 3.05,28.51 3.23,30.05 3.37,30.81 3.66,31.94 4.15,33.42 4.44,34.14 4.94,35.19 5.70,36.54 6.13,37.19 6.81,38.12 7.29,38.73 8.06,39.59 8.60,40.13 9.45,40.91 10.63,41.87 11.24,42.31 12.18,42.93 13.48,43.67 15.14,44.46 16.84,45.11 18.55,45.61 20.26,45.98 21.97,46.22 23.65,46.34 25.62,46.33 27.23,46.22 29.09,45.96 30.89,45.58 32.61,45.10 34.25,44.53 36.07,43.77 37.31,43.17 38.50,42.52 39.63,41.84 40.94,40.99 42.17,40.10 43.35,39.18 44.47,38.23 45.54,37.26 46.56,36.27 47.69,35.10 48.77,33.91 50.00,32.47 49.78,31.90 49.39,31.11 48.95,30.41 48.45,29.78 47.88,29.21 47.25,28.71 46.55,28.27 45.81,27.90 45.00,28.63 43.43,29.98 41.99,31.14 40.37,32.36 38.87,33.38 37.34,34.32 35.76,35.17 34.49,35.77 33.20,36.30 31.87,36.76 30.51,37.13 29.12,37.42 27.91,37.59 26.47,37.69 25.22,37.68 23.97,37.59 22.71,37.40 21.46,37.10 20.22,36.70 19.01,36.19 18.04,35.68 16.92,34.96 16.03,34.28 15.04,33.35 14.29,32.50 13.62,31.59 13.04,30.60 12.54,29.56 12.16,28.48 11.88,27.36 11.71,26.21 11.66,25.04 11.74,23.88 11.93,22.72 12.24,21.58 12.67,20.48 13.20,19.42 13.84,18.41 14.57,17.46 15.39,16.58 16.29,15.77 17.25,15.04 18.26,14.40 19.33,13.83 20.43,13.34 21.56,12.94 22.94,12.55 24.11,12.32 25.52,12.14 26.92,12.05 28.32,12.06 29.70,12.15 31.06,12.32 32.39,12.56 33.91,12.92ZM58.36,22.76 61.21,19.90 63.22,18.01 64.97,16.49 66.44,15.31 67.78,14.32 69.16,13.40 70.58,12.55 72.04,11.80 73.34,11.23 74.66,10.76 76.01,10.38 76.98,10.19 77.95,10.05 78.92,9.98 79.88,9.99 80.83,10.07 81.58,10.18 82.50,10.40 83.21,10.64 84.07,11.01 84.72,11.36 85.49,11.88 86.06,12.36 86.72,13.03 87.19,13.61 87.60,14.25 87.96,14.92 88.32,15.82 88.53,16.58 88.68,17.36 88.76,18.17 88.77,18.99 88.71,19.82 88.57,20.66 88.37,21.50 88.10,22.33 87.76,23.15 87.35,23.95 86.89,24.72 86.37,25.47 85.79,26.18 85.17,26.86 84.33,27.65 83.24,28.51 82.66,28.91 81.87,29.39 80.44,30.13 78.95,30.72 77.42,31.17 75.88,31.48 74.34,31.67 72.59,31.74 70.87,31.66 68.97,31.42 67.13,31.04 65.15,30.47 63.25,29.77 61.24,28.87 59.08,27.74 58.34,28.06 57.69,28.42 59.90,30.19 61.41,31.28 62.99,32.33 64.46,33.22 66.00,34.04 67.42,34.70 68.91,35.30 70.47,35.82 72.09,36.25 73.55,36.53 75.05,36.73 76.61,36.82 77.94,36.82 79.57,36.70 80.96,36.50 82.64,36.13 84.05,35.70 85.45,35.16 86.84,34.50 88.21,33.72 89.53,32.82 90.79,31.80 91.75,30.89 92.87,29.66 93.70,28.59 94.62,27.17 95.27,25.97 95.94,24.40 96.37,23.11 96.69,21.78 96.90,20.43 96.98,19.42 97.00,18.41 96.95,17.40 96.88,16.73 96.72,15.74 96.57,15.09 96.30,14.13 95.97,13.20 95.72,12.60 95.28,11.71 94.79,10.87 94.25,10.06 93.65,9.29 93.00,8.57 92.31,7.90 91.58,7.27 90.81,6.69 90.01,6.16 89.18,5.68 88.32,5.26 87.44,4.89 86.53,4.56 85.62,4.29 84.69,4.07 83.76,3.89 82.81,3.77 81.87,3.68 80.61,3.64 79.66,3.66 77.80,3.82 76.57,4.01 74.76,4.40 73.01,4.90 71.32,5.52 69.69,6.22 68.12,7.00 66.38,8.00 64.73,9.06 62.95,10.35 61.49,11.52 59.91,12.89 58.25,14.47 56.70,16.06 55.08,17.84 54.54,18.48 54.91,19.32 55.11,19.70 55.55,20.41 55.80,20.73 56.33,21.33 56.93,21.86 57.25,22.11 57.96,22.55Z`
	kephalV6LgStarPath   = `M52.25,16.91 52.37,17.49 52.52,18.06 52.68,18.60 52.86,19.13 53.07,19.63 53.29,20.12 53.54,20.58 53.80,21.03 54.08,21.45 54.39,21.85 54.71,22.24 55.06,22.60 55.42,22.95 55.80,23.27 56.21,23.58 56.63,23.86 57.08,24.12 57.54,24.37 58.03,24.59 58.53,24.79 59.06,24.98 59.60,25.14 60.17,25.28 60.75,25.41 60.17,25.53 59.60,25.67 59.06,25.84 58.53,26.02 58.03,26.23 57.54,26.45 57.08,26.69 56.63,26.96 56.21,27.24 55.80,27.54 55.42,27.87 55.06,28.21 54.71,28.58 54.39,28.96 54.08,29.37 53.80,29.79 53.54,30.23 53.29,30.70 53.07,31.18 52.86,31.69 52.68,32.21 52.52,32.76 52.37,33.32 52.25,33.91 52.13,33.32 51.98,32.76 51.82,32.21 51.64,31.69 51.43,31.18 51.21,30.70 50.97,30.23 50.70,29.79 50.42,29.37 50.11,28.96 49.79,28.58 49.45,28.21 49.08,27.87 48.70,27.54 48.29,27.24 47.87,26.96 47.42,26.69 46.96,26.45 46.47,26.23 45.97,26.02 45.44,25.84 44.90,25.67 44.34,25.53 43.75,25.41 44.34,25.28 44.90,25.14 45.44,24.98 45.97,24.79 46.47,24.59 46.96,24.37 47.42,24.12 47.87,23.86 48.29,23.58 48.70,23.27 49.08,22.95 49.45,22.60 49.79,22.24 50.11,21.85 50.42,21.45 50.70,21.03 50.97,20.58 51.21,20.12 51.43,19.63 51.64,19.13 51.82,18.60 51.98,18.06 52.13,17.49Z`
)

type vxRGB [3]float64

type kephalMarkTokens struct {
	Mono string
	A1   string
	A2   string
	A3   string
	Star string
	Glow string
}

func vxSRGBToLin(c float64) float64 {
	if c <= 0.04045 {
		return c / 12.92
	}
	return math.Pow((c+0.055)/1.055, 2.4)
}

func vxLinToSRGB(c float64) float64 {
	if c <= 0.0031308 {
		return 12.92 * c
	}
	return 1.055*math.Pow(c, 1/2.4) - 0.055
}

func vxClamp01(v float64) float64 {
	return math.Max(0, math.Min(1, v))
}

func vxColorToRGB(c style.Color) vxRGB {
	return vxRGB{float64(c.R) / 255.0, float64(c.G) / 255.0, float64(c.B) / 255.0}
}

func vxRGBToHex(c vxRGB) string {
	return fmt.Sprintf("#%02X%02X%02X",
		int(math.Round(vxClamp01(c[0])*255)),
		int(math.Round(vxClamp01(c[1])*255)),
		int(math.Round(vxClamp01(c[2])*255)),
	)
}

func vxHexToRGB(h string) vxRGB {
	h = strings.TrimPrefix(h, "#")
	if len(h) != 6 {
		return vxRGB{}
	}
	var r, g, b uint8
	_, _ = fmt.Sscanf(h, "%02X%02X%02X", &r, &g, &b)
	return vxRGB{float64(r) / 255.0, float64(g) / 255.0, float64(b) / 255.0}
}

func vxToOKLCH(c vxRGB) (L, C, H float64) {
	r, g, b := vxSRGBToLin(c[0]), vxSRGBToLin(c[1]), vxSRGBToLin(c[2])
	l := math.Cbrt(0.4122214708*r + 0.5363325363*g + 0.0514459929*b)
	m := math.Cbrt(0.2119034982*r + 0.6806995451*g + 0.1073969566*b)
	s := math.Cbrt(0.0883024619*r + 0.2817188376*g + 0.6299787005*b)
	L = 0.2104542553*l + 0.7936177850*m - 0.0040720468*s
	a := 1.9779984951*l - 2.4285922050*m + 0.4505937099*s
	bb := 0.0259040371*l + 0.7827717662*m - 0.8086757660*s
	return L, math.Hypot(a, bb), math.Mod(math.Atan2(bb, a)*180/math.Pi+360, 360)
}

func vxOKLCHToHex(L, C, H float64) string {
	L = vxClamp01(L)
	C = math.Max(0, C)
	for i := 0; i < 40; i++ {
		a, b := C*math.Cos(H*math.Pi/180), C*math.Sin(H*math.Pi/180)
		l := math.Pow(L+0.3963377774*a+0.2158037573*b, 3)
		m := math.Pow(L-0.1055613458*a-0.0638541728*b, 3)
		s := math.Pow(L-0.0894841775*a-1.2914855480*b, 3)
		rgb := vxRGB{
			4.0767416621*l - 3.3077115913*m + 0.2309699292*s,
			-1.2684380046*l + 2.6097574011*m - 0.3413193965*s,
			-0.0041960863*l - 0.7034186147*m + 1.7076147010*s,
		}
		ok := true
		for _, v := range rgb {
			if v < -1e-4 || v > 1+1e-4 {
				ok = false
			}
		}
		if ok || i == 39 {
			return vxRGBToHex(vxRGB{
				vxLinToSRGB(math.Max(0, rgb[0])),
				vxLinToSRGB(math.Max(0, rgb[1])),
				vxLinToSRGB(math.Max(0, rgb[2])),
			})
		}
		C *= 0.92
	}
	return "#7C5CF0"
}

func vxRelLum(c vxRGB) float64 {
	return 0.2126*vxSRGBToLin(c[0]) + 0.7152*vxSRGBToLin(c[1]) + 0.0722*vxSRGBToLin(c[2])
}

func vxContrast(a, b vxRGB) float64 {
	x, y := vxRelLum(a), vxRelLum(b)
	if x > y {
		x, y = y, x
	}
	return (y + 0.05) / (x + 0.05)
}

// deriveKephalMarkTokens implements Kephal Logo v6 OKLCH theme-adaptive derivation
// (clamping contrast >= 3:1 against bg and deriving the 3-stop ribbon gradient + star).
func deriveKephalMarkTokens(accent, bg style.Color, dark bool) kephalMarkTokens {
	accRGB := vxColorToRGB(accent)
	bgRGB := vxColorToRGB(bg)
	_, c0, _ := vxToOKLCH(accRGB)
	monoHex := vxRGBToHex(accRGB)
	L, C, H := vxToOKLCH(accRGB)
	for i := 0; i < 30 && vxContrast(vxHexToRGB(monoHex), bgRGB) < 3.0; i++ {
		if vxRelLum(bgRGB) < 0.2 {
			L += 0.02
		} else {
			L -= 0.02
		}
		monoHex = vxOKLCHToHex(L, C, H)
	}
	L, C, H = vxToOKLCH(vxHexToRGB(monoHex))
	dh := -14.0
	if c0 < 0.035 {
		dh = 0
	}
	tk := kephalMarkTokens{
		Mono: monoHex,
		Glow: vxOKLCHToHex(L, C, H),
	}
	if dark {
		tk.A1 = vxOKLCHToHex(math.Min(L+0.14, 0.93), C*0.75, H-dh)
		tk.A2 = vxOKLCHToHex(L+0.02, C, H)
		tk.A3 = vxOKLCHToHex(math.Max(L-0.06, 0.45), C*1.05, H+dh)
		tk.Star = vxOKLCHToHex(0.97, math.Min(C, 0.05)*0.6, H)
	} else {
		tk.A1 = vxOKLCHToHex(math.Min(L+0.07, 0.80), C*0.90, H-dh)
		tk.A2 = vxOKLCHToHex(L, C, H)
		tk.A3 = vxOKLCHToHex(math.Max(L-0.10, 0.34), C*0.95, H+dh)
		tk.Star = vxOKLCHToHex(math.Max(L-0.16, 0.28), C, H+dh*0.5)
	}
	return tk
}

func paletteBrandAccent(p palette) style.Color {
	if p.Spring {
		if p.Dark {
			return p.Primary
		}
		return p.PrimaryFill
	}
	if p.PrimaryFill.A > 0 {
		return p.PrimaryFill
	}
	if p.Primary.A > 0 {
		return p.Primary
	}
	return p.Accent
}

func paletteBrandSurface(p palette) style.Color {
	if p.Canvas.A > 0 {
		return frostedOpaqueFallback(p.Canvas)
	}
	if p.Dark {
		return style.Hex("#121626")
	}
	return style.Hex("#FFFFFF")
}

type kephalBrandCacheKey struct {
	accent style.Color
	bg     style.Color
	dark   bool
	large  bool
}

var kephalBrandSVGCache sync.Map

// kephalBrandSVGForPalette returns a cached, theme-adapted Kephal v6 Strategy B
// accent-gradient vector mark (*ui.SVG) with explicit hex stops for native MyGo rendering.
func kephalBrandSVGForPalette(p palette, large bool) *ui.SVG {
	acc := frostedOpaqueFallback(paletteBrandAccent(p))
	bg := paletteBrandSurface(p)
	key := kephalBrandCacheKey{accent: acc, bg: bg, dark: p.Dark, large: large}
	if cached, ok := kephalBrandSVGCache.Load(key); ok {
		return cached.(*ui.SVG)
	}
	tk := deriveKephalMarkTokens(acc, bg, p.Dark)
	svg := buildKephalAccentSVG(tk, large)
	kephalBrandSVGCache.Store(key, svg)
	return svg
}

func buildKephalAccentSVG(tk kephalMarkTokens, large bool) *ui.SVG {
	var raw string
	if large {
		raw = fmt.Sprintf(
			`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 50" width="100" height="50">`+
				`<defs>`+
				`<linearGradient id="vx-lg-g" x1="0" y1="1" x2="1" y2="0">`+
				`<stop offset="0" stop-color="%s"/>`+
				`<stop offset="0.5" stop-color="%s"/>`+
				`<stop offset="1" stop-color="%s"/>`+
				`</linearGradient>`+
				`<radialGradient id="vx-lg-r" cx="50%%" cy="50%%" r="50%%">`+
				`<stop offset="0" stop-color="%s" stop-opacity="0.42"/>`+
				`<stop offset="1" stop-color="%s" stop-opacity="0"/>`+
				`</radialGradient>`+
				`</defs>`+
				`<circle cx="52.25" cy="25.41" r="22.10" fill="url(#vx-lg-r)"/>`+
				`<path d="%s" fill="url(#vx-lg-g)" fill-rule="evenodd"/>`+
				`<path d="%s" fill="%s"/>`+
				`</svg>`,
			tk.A3, tk.A2, tk.A1,
			tk.Glow, tk.Glow,
			kephalV6LgLoopPath,
			kephalV6LgStarPath, tk.Star,
		)
	} else {
		raw = fmt.Sprintf(
			`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 50" width="100" height="50">`+
				`<defs>`+
				`<linearGradient id="vx-sm-g" x1="0" y1="1" x2="1" y2="0">`+
				`<stop offset="0" stop-color="%s"/>`+
				`<stop offset="0.5" stop-color="%s"/>`+
				`<stop offset="1" stop-color="%s"/>`+
				`</linearGradient>`+
				`</defs>`+
				`<path d="%s" fill="url(#vx-sm-g)" fill-rule="evenodd"/>`+
				`<path d="%s" fill="%s"/>`+
				`</svg>`,
			tk.A3, tk.A2, tk.A1,
			kephalV6SmLoopPath,
			kephalV6SmStarPath, tk.Star,
		)
	}
	return ui.MustParseSVG([]byte(raw))
}

// kephalBrandMark renders the open theme-adaptive Kephal v6 Strategy B mark
// in its native 2:1 aspect slot (width = height*2, height = height).
func kephalBrandMark(p palette, height float32) {
	svg := kephalBrandSVGForPalette(p, height > 24)
	ui.Image(svg).Fit(ui.Contain).Style(style.Width(height*2), style.Height(height), style.NoShrink(true))
}

// kephalBrandMarkReactive renders the open theme-adaptive Kephal v6 Strategy B mark
// in its native 2:1 aspect slot (width = size*2, height = size), repainting reactively
// whenever the palette signal changes without rebuilding parent views.
func kephalBrandMarkReactive(pal func() palette, size float32) ui.Element {
	large := size > 24
	el := ui.Box().Role(ui.RoleImage).Style(
		style.Width(size*2),
		style.Height(size),
		style.NoShrink(true),
	)
	ui.Effect(func() {
		_ = pal()
		el.Repaint()
	})
	el.Draw(func(pt *ui.Painter, r ui.Rect) {
		if r.W <= 0 || r.H <= 0 {
			return
		}
		p := ui.Untrack(pal)
		if svg := kephalBrandSVGForPalette(p, large); svg != nil {
			pt.Image(svg, r, ui.Contain)
		}
	})
	return el
}

func vxMixRGB(a, b vxRGB, t float64) vxRGB {
	return vxRGB{
		a[0]*(1-t) + b[0]*t,
		a[1]*(1-t) + b[1]*t,
		a[2]*(1-t) + b[2]*t,
	}
}

type kephalTileTokens struct {
	Tile1     string
	Tile2     string
	Stroke    string
	Hi        string
	HiOpacity float64
}

// deriveKephalTileTokens mirrors Kephal Logo v6 Strategy C (neutral glass tile) derivation:
// translucent light glass in Light mode, luminous nocturnal glass in Dark mode, delicately tinted
// by the active theme's accent and surface colors.
func deriveKephalTileTokens(p palette) kephalTileTokens {
	acc := vxColorToRGB(frostedOpaqueFallback(paletteBrandAccent(p)))
	bg := vxColorToRGB(paletteBrandSurface(p))
	bg2 := bg
	if p.Bg2.A > 0 {
		bg2 = vxColorToRGB(frostedOpaqueFallback(p.Bg2))
	}
	white := vxRGB{1, 1, 1}
	black := vxRGB{0, 0, 0}
	if p.Dark {
		return kephalTileTokens{
			Tile1:     vxRGBToHex(vxMixRGB(bg2, white, 0.14)),
			Tile2:     vxRGBToHex(vxMixRGB(vxMixRGB(bg2, acc, 0.12), white, 0.04)),
			Stroke:    vxRGBToHex(vxMixRGB(bg2, white, 0.22)),
			Hi:        "#FFFFFF",
			HiOpacity: 0.14,
		}
	}
	return kephalTileTokens{
		Tile1:     "#FFFFFF",
		Tile2:     vxRGBToHex(vxMixRGB(vxMixRGB(bg, acc, 0.08), black, 0.02)),
		Stroke:    vxRGBToHex(vxMixRGB(bg, black, 0.12)),
		Hi:        "#FFFFFF",
		HiOpacity: 0.90,
	}
}

type kephalAppIconCacheKey struct {
	accent style.Color
	bg     style.Color
	bg2    style.Color
	dark   bool
	macOS  bool
}

var (
	kephalAppIconPNGCache sync.Map
	kephalAppIconSVGCache sync.Map
)

// kephalAppIconSVGForPalette returns a cached, theme-adapted Kephal v6 Strategy C
// glass-tile app icon vector (*ui.SVG).
func kephalAppIconSVGForPalette(p palette, macOS bool) *ui.SVG {
	acc := frostedOpaqueFallback(paletteBrandAccent(p))
	bg := paletteBrandSurface(p)
	bg2 := bg
	if p.Bg2.A > 0 {
		bg2 = frostedOpaqueFallback(p.Bg2)
	}
	key := kephalAppIconCacheKey{accent: acc, bg: bg, bg2: bg2, dark: p.Dark, macOS: macOS}
	if cached, ok := kephalAppIconSVGCache.Load(key); ok {
		return cached.(*ui.SVG)
	}
	svg := kephalAppIconSVG(p, macOS)
	kephalAppIconSVGCache.Store(key, svg)
	return svg
}

// kephalAppIconReactive renders the real theme-adaptive Kephal squircle app icon
// (matching the Dock / window icon) inside a square size×size frame without overflow.
func kephalAppIconReactive(pal func() palette, size float32) ui.Element {
	el := ui.Box().Role(ui.RoleImage).Label("Kephal").Style(
		style.Width(size),
		style.Height(size),
		style.NoShrink(true),
	)
	ui.Effect(func() {
		_ = pal()
		el.Repaint()
	})
	el.Draw(func(pt *ui.Painter, r ui.Rect) {
		if r.W <= 0 || r.H <= 0 {
			return
		}
		p := ui.Untrack(pal)
		if svg := kephalAppIconSVGForPalette(p, false); svg != nil {
			pt.Image(svg, r, ui.Contain)
		}
	})
	return el
}

// kephalAppIconSVG builds the Strategy C glass-tile SVG for any Kephal theme + appearance.
// When macOS is true, the 100x100 squircle is placed inside a 121.4x121.4 viewBox (82.4%
// Apple HIG Dock safe-zone); otherwise 94% Windows/Linux taskbar sizing.
func kephalAppIconSVG(p palette, macOS bool) *ui.SVG {
	acc := frostedOpaqueFallback(paletteBrandAccent(p))
	bg := paletteBrandSurface(p)
	tk := deriveKephalMarkTokens(acc, bg, p.Dark)
	tile := deriveKephalTileTokens(p)

	viewBox := "-3.2 -3.2 106.4 106.4"
	if macOS {
		viewBox = "-10.7 -10.7 121.4 121.4"
	}

	raw := fmt.Sprintf(
		`<svg xmlns="http://www.w3.org/2000/svg" viewBox="%s" width="512" height="512">`+
			`<defs>`+
			`<linearGradient id="vx-tile-bg" x1="0" y1="0" x2="0" y2="1">`+
			`<stop offset="0" stop-color="%s"/>`+
			`<stop offset="1" stop-color="%s"/>`+
			`</linearGradient>`+
			`<clipPath id="vx-tile-clip"><path d="%s"/></clipPath>`+
			`<linearGradient id="vx-tile-g" x1="0" y1="1" x2="1" y2="0">`+
			`<stop offset="0" stop-color="%s"/>`+
			`<stop offset="0.5" stop-color="%s"/>`+
			`<stop offset="1" stop-color="%s"/>`+
			`</linearGradient>`+
			`<radialGradient id="vx-tile-r" cx="50%%" cy="50%%" r="50%%">`+
			`<stop offset="0" stop-color="%s" stop-opacity="0.45"/>`+
			`<stop offset="1" stop-color="%s" stop-opacity="0"/>`+
			`</radialGradient>`+
			`</defs>`+
			`<path d="%s" fill="url(#vx-tile-bg)"/>`+
			`<g clip-path="url(#vx-tile-clip)">`+
			`<path d="%s" fill="none" stroke="%s" stroke-opacity="%.2f" stroke-width="3.0" transform="translate(0 1.2)"/>`+
			`</g>`+
			`<path d="%s" fill="none" stroke="%s" stroke-width="1.35"/>`+
			`<g transform="translate(8 28) scale(0.84)">`+
			`<circle cx="52.25" cy="25.41" r="22.10" fill="url(#vx-tile-r)"/>`+
			`<path d="%s" fill="url(#vx-tile-g)" fill-rule="evenodd"/>`+
			`<path d="%s" fill="%s"/>`+
			`</g>`+
			`</svg>`,
		viewBox,
		tile.Tile1, tile.Tile2,
		kephalV6SquirclePath,
		tk.A3, tk.A2, tk.A1,
		tk.Glow, tk.Glow,
		kephalV6SquirclePath,
		kephalV6SquirclePath, tile.Hi, tile.HiOpacity,
		kephalV6SquirclePath, tile.Stroke,
		kephalV6LgLoopPath,
		kephalV6LgStarPath, tk.Star,
	)
	return ui.MustParseSVG([]byte(raw))
}

// applySoftMacDockShadow composites a smooth 3-pass separable box-blur ambient drop shadow
// (O(W*H) running sum, ~2ms at 512x512, zero stepped banding) beneath the macOS HIG squircle.
func applySoftMacDockShadow(src *image.RGBA, dark bool) *image.RGBA {
	w, h := src.Bounds().Dx(), src.Bounds().Dy()
	dy := max(1, int(math.Round(float64(h)*0.014)))
	rad := max(2, int(math.Round(float64(h)*0.022)))
	aBuf := make([]float32, w*h)
	for y := 0; y < h; y++ {
		ty := y + dy
		if ty < 0 || ty >= h {
			continue
		}
		for x := 0; x < w; x++ {
			aBuf[ty*w+x] = float32(src.Pix[src.PixOffset(x, y)+3]) / 255.0
		}
	}
	tmp := make([]float32, w*h)
	boxPass := func() {
		win := float32(2*rad + 1)
		for y := 0; y < h; y++ {
			row := y * w
			sum := float32(0)
			for i := -rad; i <= rad; i++ {
				xx := min(w-1, max(0, i))
				sum += aBuf[row+xx]
			}
			for x := 0; x < w; x++ {
				tmp[row+x] = sum / win
				subX := max(0, x-rad)
				addX := min(w-1, x+rad+1)
				sum += aBuf[row+addX] - aBuf[row+subX]
			}
		}
		for x := 0; x < w; x++ {
			sum := float32(0)
			for j := -rad; j <= rad; j++ {
				yy := min(h-1, max(0, j))
				sum += tmp[yy*w+x]
			}
			for y := 0; y < h; y++ {
				aBuf[y*w+x] = sum / win
				subY := max(0, y-rad)
				addY := min(h-1, y+rad+1)
				sum += tmp[addY*w+x] - tmp[subY*w+x]
			}
		}
	}
	// Three box passes closely approximate a continuous Gaussian blur.
	boxPass()
	boxPass()
	boxPass()

	shAlpha := float32(0.22)
	shR, shG, shB := float32(10), float32(20), float32(18)
	if dark {
		shAlpha = 0.34
		shR, shG, shB = 0, 0, 0
	}
	out := image.NewRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			off := src.PixOffset(x, y)
			// src is premultiplied RGBA from (*ui.SVG).Image
			fr := float32(src.Pix[off+0])
			fg := float32(src.Pix[off+1])
			fb := float32(src.Pix[off+2])
			fa := float32(src.Pix[off+3]) / 255.0

			ba := clampF32(aBuf[y*w+x]*shAlpha, 0, 1)
			invFA := 1 - fa
			// Premultiplied source-over: C_out = C_fg + C_bg * (1 - a_fg)
			or := fr + shR*ba*invFA
			og := fg + shG*ba*invFA
			ob := fb + shB*ba*invFA
			oa := fa + ba*invFA

			out.Pix[off+0] = uint8(clampF32(or+0.5, 0, 255))
			out.Pix[off+1] = uint8(clampF32(og+0.5, 0, 255))
			out.Pix[off+2] = uint8(clampF32(ob+0.5, 0, 255))
			out.Pix[off+3] = uint8(clampF32(oa*255+0.5, 0, 255))
		}
	}
	return out
}

// kephalAppIconPNG returns cached PNG bytes of the theme-adaptive Strategy C glass tile
// for macOS Dock (512x512 HIG safe-zone) or Windows/Linux window icon (256x256).
func kephalAppIconPNG(p palette, macOS bool) []byte {
	acc := frostedOpaqueFallback(paletteBrandAccent(p))
	bg := paletteBrandSurface(p)
	bg2 := bg
	if p.Bg2.A > 0 {
		bg2 = frostedOpaqueFallback(p.Bg2)
	}
	key := kephalAppIconCacheKey{accent: acc, bg: bg, bg2: bg2, dark: p.Dark, macOS: macOS}
	if cached, ok := kephalAppIconPNGCache.Load(key); ok {
		return cached.([]byte)
	}
	size := 256
	if macOS {
		size = 512
	}
	img := kephalAppIconSVGForPalette(p, macOS).Image(size, size, color.Transparent)
	if macOS {
		img = applySoftMacDockShadow(img, p.Dark)
	}
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil || buf.Len() == 0 {
		if macOS {
			return kephalMacDockIconPNG
		}
		return kephalWinAppIconPNG
	}
	out := buf.Bytes()
	kephalAppIconPNGCache.Store(key, out)
	return out
}
