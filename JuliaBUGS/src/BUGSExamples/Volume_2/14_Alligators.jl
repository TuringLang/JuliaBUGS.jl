name = "Alligators: multinomial - logistic regression"

original = """
model {

    # PRIORS
    alpha[1] <- 0; # zero contrast for baseline food
    for (k in 2 : K) { 
        alpha[k] ~ dnorm(0, 0.00001) # vague priors
    } 

    # Loop around lakes:
    for (k in 1 : K){  
        beta[1, k] <- 0 # corner-point contrast with first lake 
    } 
    for (i in 2 : I) {     
        beta[i, 1] <- 0; # zero contrast for baseline food
        for (k in 2 : K){  
            beta[i, k] ~ dnorm(0, 0.00001) # vague priors
        } 
    }

    # Loop around sizes:
    for (k in 1 : K){  
        gamma[1, k] <- 0 # corner-point contrast with first size 
    }  
    for (j in 2 : J) {     
        gamma[j, 1] <- 0; # zero contrast for baseline food
        for (k in 2 : K){ 
            gamma[j, k] ~ dnorm(0, 0.00001) # vague priors
        } 
    }

    # LIKELIHOOD    
    for (i in 1 : I) { # loop around lakes
        for (j in 1 : J) { # loop around sizes

            # Fit standard Poisson regressions relative to baseline
            lambda[i, j] ~ dflat() # vague priors 
            for (k in 1 : K) { # loop around foods
                X[i, j, k] ~ dpois(mu[i, j, k])
                log(mu[i, j, k]) <- lambda[i, j] + alpha[k] + beta[i, k] + gamma[j, k]
            }
        }  
    }

    # TRANSFORM OUTPUT TO ENABLE COMPARISON 
    # WITH AGRESTI'S RESULTS
    for (k in 1 : K) { # loop around foods
        for (i in 1 : I) { # loop around lakes
            b[i, k] <- beta[i, k] - mean(beta[, k]); # sum to zero constraint
        }
        for (j in 1 : J) { # loop around sizes
            g[j, k] <- gamma[j, k] - mean(gamma[, k]); # sum to zero constraint
        }
    }
}  
"""

data = (
    I = 4,
    J = 2,
    K = 5,
    X = let X = Array{Int, 3}(undef, 4, 2, 5)
        X[1, 1, :] = [23, 4, 2, 2, 8]
        X[1, 2, :] = [7, 0, 1, 3, 5]
        X[2, 1, :] = [5, 11, 1, 0, 3]
        X[2, 2, :] = [13, 8, 6, 1, 0]
        X[3, 1, :] = [5, 11, 2, 1, 5]
        X[3, 2, :] = [8, 7, 6, 3, 5]
        X[4, 1, :] = [16, 19, 1, 2, 3]
        X[4, 2, :] = [17, 1, 0, 1, 3]
        X
    end)

inits = (
    alpha = [missing, 0, 0, 0, 0],
    beta = [missing missing missing missing missing
            missing 0 0 0 0
            missing 0 0 0 0
            missing 0 0 0 0
            missing 0 0 0 0],
    gamma = [missing missing missing missing missing
             missing 0 0 0 0],
    lambda = [0 0
              0 0
              0 0
              0 0]
)
inits_alternative = (
    alpha = [missing, 1, 1, 1, 1],
    beta = [missing missing missing missing missing
            missing 2 2 2 2
            missing 2 2 2 2
            missing 2 2 2 2],
    gamma = [missing missing missing missing missing
             missing 3 3 3 3],
    lambda = [4 4
              4 4
              4 4
              4 4]
)

reference_results = (
    var"b[1,2]" = (mean = -1.809, std = 0.4705, mc_error = 0.03024),
    var"b[1,3]" = (mean = -0.337, std = 0.614, mc_error = 0.02376),
    var"b[1,4]" = (mean = 0.5645, std = 0.5681, mc_error = 0.01522),
    var"b[1,5]" = (mean = 0.2861, std = 0.3644, mc_error = 0.01149),
    var"b[2,2]" = (mean = 0.8471, std = 0.3415, mc_error = 0.01698),
    var"b[2,3]" = (mean = 0.9382, std = 0.5172, mc_error = 0.01558),
    var"b[2,4]" = (mean = -1.279, std = 1.01, mc_error = 0.02699),
    var"b[2,5]" = (mean = -0.6744, std = 0.54, mc_error = 0.0157),
    var"b[3,2]" = (mean = 1.076, std = 0.3502, mc_error = 0.0162),
    var"b[3,3]" = (mean = 1.451, std = 0.5103, mc_error = 0.01207),
    var"b[3,4]" = (mean = 0.9416, std = 0.5918, mc_error = 0.01342),
    var"b[3,5]" = (mean = 0.9967, std = 0.3929, mc_error = 0.01115),
    var"b[4,2]" = (mean = -0.1136, std = 0.2929, mc_error = 0.01295),
    var"b[4,3]" = (mean = -2.053, std = 1.007, mc_error = 0.01081),
    var"b[4,4]" = (mean = -0.2273, std = 0.6213, mc_error = 0.01092),
    var"b[4,5]" = (mean = -0.6084, std = 0.4099, mc_error = 0.008046),
    var"g[1,2]" = (mean = 0.7646, std = 0.2024, mc_error = 0.01025),
    var"g[1,3]" = (mean = -0.1807, std = 0.3109, mc_error = 0.01371),
    var"g[1,4]" = (mean = -0.343, std = 0.3391, mc_error = 0.01314),
    var"g[1,5]" = (mean = 0.1898, std = 0.235, mc_error = 0.008351),
    var"g[2,2]" = (mean = -0.7646, std = 0.2024, mc_error = 0.01025),
    var"g[2,3]" = (mean = 0.1807, std = 0.3109, mc_error = 0.01371),
    var"g[2,4]" = (mean = 0.343, std = 0.3391, mc_error = 0.01314),
    var"g[2,5]" = (mean = -0.1898, std = 0.235, mc_error = 0.008351)
)

alligators = Example(
    name, original, data, inits, inits_alternative, reference_results)
