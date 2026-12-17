struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

fn f(n: i32) -> D {
    let a = D { id: 1 };
    for i in 0..5 {
        let b = D { id: 10 + i };
        while true {
            let c = D { id: 20 + i };
            if i == n {
                return D { id: 99 };
            }
            break;
        }
    }
    D { id: 50 }
}

fn main() {
    let x = f(1);
    println!("{}", x.id);
    let y = f(9);
    println!("{}", y.id);
}
